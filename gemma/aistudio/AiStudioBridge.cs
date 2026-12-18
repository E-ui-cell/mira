using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

public sealed class GemmaAiStudioBridgeHost : IDisposable
{
    private readonly TcpListener listener;
    private readonly string allowedOrigin;
    private TcpClient client;
    private NetworkStream stream;
    private bool disposed;

    public bool IsConnected
    {
        get { return client != null && client.Connected && stream != null; }
    }

    public GemmaAiStudioBridgeHost(int port, string extensionOrigin)
    {
        if (port < 1024 || port > 65535) throw new ArgumentOutOfRangeException("port");
        if (String.IsNullOrWhiteSpace(extensionOrigin)) throw new ArgumentException("Extension origin is required.");
        allowedOrigin = extensionOrigin;
        listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start(1);
    }

    public void Accept(int timeoutMilliseconds)
    {
        if (disposed) throw new ObjectDisposedException("GemmaAiStudioBridgeHost");
        IAsyncResult pending = listener.BeginAcceptTcpClient(null, null);
        if (!pending.AsyncWaitHandle.WaitOne(timeoutMilliseconds))
        {
            try { listener.Stop(); } catch { }
            throw new TimeoutException("The GEMMA Chrome extension did not connect to the local bridge.");
        }

        client = listener.EndAcceptTcpClient(pending);
        client.NoDelay = true;
        stream = client.GetStream();
        stream.ReadTimeout = 15000;
        string headers = ReadHeaders();
        string[] lines = headers.Split(new string[] { "\r\n" }, StringSplitOptions.None);
        if (lines.Length == 0 || !lines[0].StartsWith("GET /gemma HTTP/", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("Unexpected local bridge request path.");

        string origin = HeaderValue(lines, "Origin");
        if (!String.Equals(origin, allowedOrigin, StringComparison.Ordinal))
            throw new UnauthorizedAccessException("The local bridge accepted a connection from an unrecognized Chrome extension.");

        string key = HeaderValue(lines, "Sec-WebSocket-Key");
        string upgrade = HeaderValue(lines, "Upgrade");
        if (String.IsNullOrWhiteSpace(key) || !String.Equals(upgrade, "websocket", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("The local connection did not request a WebSocket upgrade.");

        string accept;
        using (SHA1 sha = SHA1.Create())
        {
            byte[] hash = sha.ComputeHash(Encoding.ASCII.GetBytes(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"));
            accept = Convert.ToBase64String(hash);
        }
        string response = "HTTP/1.1 101 Switching Protocols\r\n" +
                          "Upgrade: websocket\r\n" +
                          "Connection: Upgrade\r\n" +
                          "Sec-WebSocket-Accept: " + accept + "\r\n\r\n";
        byte[] responseBytes = Encoding.ASCII.GetBytes(response);
        stream.Write(responseBytes, 0, responseBytes.Length);
        stream.Flush();
    }

    public string ReceiveText(int timeoutMilliseconds)
    {
        if (!IsConnected) throw new InvalidOperationException("Chrome extension bridge is not connected.");
        stream.ReadTimeout = Math.Max(250, timeoutMilliseconds);
        while (true)
        {
            int first = ReadByteRequired();
            int second = ReadByteRequired();
            bool final = (first & 0x80) != 0;
            int opcode = first & 0x0F;
            bool masked = (second & 0x80) != 0;
            ulong length = (ulong)(second & 0x7F);

            if (!final) throw new InvalidDataException("Fragmented WebSocket messages are not supported.");
            if (!masked) throw new InvalidDataException("Chrome extension WebSocket frames must be masked.");

            if (length == 126)
            {
                byte[] extended = ReadExact(2);
                length = (ulong)((extended[0] << 8) | extended[1]);
            }
            else if (length == 127)
            {
                byte[] extended = ReadExact(8);
                length = 0;
                for (int i = 0; i < 8; i++) length = (length << 8) | extended[i];
            }
            if (length > 67108864UL) throw new InvalidDataException("WebSocket message exceeds 64 MiB.");

            byte[] mask = ReadExact(4);
            byte[] payload = ReadExact((int)length);
            for (int i = 0; i < payload.Length; i++) payload[i] = (byte)(payload[i] ^ mask[i & 3]);

            if (opcode == 8) throw new EndOfStreamException("Chrome extension closed the bridge.");
            if (opcode == 9)
            {
                SendFrame(10, payload);
                continue;
            }
            if (opcode == 10) continue;
            if (opcode != 1) continue;
            return Encoding.UTF8.GetString(payload);
        }
    }

    public void SendText(string text)
    {
        if (!IsConnected) throw new InvalidOperationException("Chrome extension bridge is not connected.");
        byte[] payload = Encoding.UTF8.GetBytes(text ?? String.Empty);
        SendFrame(1, payload);
    }

    private string ReadHeaders()
    {
        MemoryStream buffer = new MemoryStream();
        int state = 0;
        while (buffer.Length < 16384)
        {
            int value = ReadByteRequired();
            buffer.WriteByte((byte)value);
            if ((state == 0 && value == 13) || (state == 2 && value == 13)) state++;
            else if ((state == 1 && value == 10) || (state == 3 && value == 10)) state++;
            else state = value == 13 ? 1 : 0;
            if (state == 4) return Encoding.ASCII.GetString(buffer.ToArray());
        }
        throw new InvalidDataException("WebSocket handshake headers are too large.");
    }

    private static string HeaderValue(string[] lines, string name)
    {
        string prefix = name + ":";
        foreach (string line in lines)
        {
            if (line.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                return line.Substring(prefix.Length).Trim();
        }
        return String.Empty;
    }

    private int ReadByteRequired()
    {
        int value = stream.ReadByte();
        if (value < 0) throw new EndOfStreamException("Chrome extension disconnected.");
        return value;
    }

    private byte[] ReadExact(int count)
    {
        byte[] result = new byte[count];
        int offset = 0;
        while (offset < count)
        {
            int read = stream.Read(result, offset, count - offset);
            if (read <= 0) throw new EndOfStreamException("Chrome extension disconnected.");
            offset += read;
        }
        return result;
    }

    private void SendFrame(int opcode, byte[] payload)
    {
        using (MemoryStream frame = new MemoryStream())
        {
            frame.WriteByte((byte)(0x80 | opcode));
            if (payload.Length < 126)
            {
                frame.WriteByte((byte)payload.Length);
            }
            else if (payload.Length <= 65535)
            {
                frame.WriteByte(126);
                frame.WriteByte((byte)((payload.Length >> 8) & 0xFF));
                frame.WriteByte((byte)(payload.Length & 0xFF));
            }
            else
            {
                frame.WriteByte(127);
                ulong length = (ulong)payload.Length;
                for (int i = 7; i >= 0; i--) frame.WriteByte((byte)((length >> (i * 8)) & 0xFF));
            }
            frame.Write(payload, 0, payload.Length);
            byte[] bytes = frame.ToArray();
            stream.Write(bytes, 0, bytes.Length);
            stream.Flush();
        }
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        try { if (stream != null) stream.Dispose(); } catch { }
        try { if (client != null) client.Close(); } catch { }
        try { if (listener != null) listener.Stop(); } catch { }
    }
}