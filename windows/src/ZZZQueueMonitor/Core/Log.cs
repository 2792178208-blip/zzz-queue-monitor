// Log.cs · 日志（文件 + 内存尾部 + 界面事件）

using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace ZZZQueueMonitor;

public static class Log
{
    static readonly object Gate = new();
    static readonly List<string> TailLines = new();
    static string _logFile = "";

    public static bool EchoToConsole { get; set; } = false;
    public static event Action<string>? LineAppended;

    public static string LogFile => _logFile;
    public static string LogDir => _logFile.Length > 0 ? Path.GetDirectoryName(_logFile) ?? "" : "";

    public static void Configure(string? logFile = null)
    {
        string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ZZZQueueMonitor");
        if (string.IsNullOrEmpty(dir) || dir == "ZZZQueueMonitor") dir = Settings.ConfigDir;
        Directory.CreateDirectory(dir);
        var envFile = Environment.GetEnvironmentVariable("ZZZ_LOG_FILE");
        string file = logFile ?? (string.IsNullOrEmpty(envFile) ? "monitor.log" : envFile);
        _logFile = Path.IsPathRooted(file) ? file : Path.Combine(dir, file);
        try
        {
            if (File.Exists(_logFile))
            {
                var lines = File.ReadAllLines(_logFile, Encoding.UTF8);
                int start = Math.Max(0, lines.Length - 400);
                for (int i = start; i < lines.Length; i++) TailLines.Add(lines[i]);
            }
        }
        catch { }
    }

    public static string MaskSensitive(string s) => Parser.MaskSensitive(s);

    public static void Write(string msg)
    {
        string line = $"[{DateTime.Now:HH:mm:ss}] {MaskSensitive(msg)}";
        lock (Gate)
        {
            TailLines.Add(line);
            if (TailLines.Count > 600) TailLines.RemoveRange(0, TailLines.Count - 600);
            try
            {
                if (_logFile.Length > 0)
                {
                    if (File.Exists(_logFile) && new FileInfo(_logFile).Length > 4_000_000)
                    {
                        var backup = _logFile + ".1";
                        try { if (File.Exists(backup)) File.Delete(backup); } catch { }
                        try { File.Move(_logFile, backup); } catch { }
                    }
                    File.AppendAllText(_logFile, line + "\n", Encoding.UTF8);
                }
            }
            catch { }
        }
        if (EchoToConsole)
        {
            try { Console.WriteLine(line); } catch { }
        }
        try { LineAppended?.Invoke(line); } catch { }
    }

    public static string[] Tail(int n)
    {
        lock (Gate)
        {
            int start = Math.Max(0, TailLines.Count - n);
            return TailLines.GetRange(start, TailLines.Count - start).ToArray();
        }
    }
}
