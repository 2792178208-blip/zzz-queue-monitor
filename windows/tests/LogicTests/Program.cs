using System;
using System.Text;
using ZZZQueueMonitor;

Console.OutputEncoding = Encoding.UTF8;
L10n.Init("zh");
Settings.ConfigDir = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "zzzq_logic_tests");
bool ok = LogicTests.Run(Console.WriteLine);
return ok ? 0 : 1;
