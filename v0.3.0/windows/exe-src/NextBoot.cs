using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Security.Principal;

namespace NextBoot
{
    class Program
    {
        static int Main(string[] args)
        {
            // 1) 没有管理员权限就用 runas 重启自己（exe 更高层，不依赖 bat）
            if (!IsAdmin())
            {
                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = Assembly.GetExecutingAssembly().Location,
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    Process.Start(psi);
                    return 0;
                }
                catch (Exception)
                {
                    Console.WriteLine("[错误] 需要管理员权限；UAC 提权被取消或失败。");
                    Console.WriteLine("按回车退出…");
                    Console.ReadLine();
                    return 1;
                }
            }

            // 2) 从嵌入资源释放 ps1 到临时目录（UTF-8 BOM）
            string ps1;
            using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("NextBoot.refind-next.ps1"))
            {
                if (stream == null)
                {
                    Console.WriteLine("[错误] 内嵌脚本资源丢失。");
                    return 2;
                }
                using (var reader = new StreamReader(stream))
                    ps1 = reader.ReadToEnd();
            }

            string tmp = Path.Combine(Path.GetTempPath(),
                "nextboot-" + Guid.NewGuid().ToString("N") + ".ps1");
            var utf8Bom = new System.Text.UTF8Encoding(true);
            File.WriteAllText(tmp, ps1, utf8Bom);

            try
            {
                // 3) 调用 PowerShell -File 执行（没有 -Command 引号嵌套问题）
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + tmp + "\"",
                    UseShellExecute = false
                };
                var proc = Process.Start(psi);
                proc.WaitForExit();
                return proc.ExitCode;
            }
            catch (Exception ex)
            {
                Console.WriteLine("[错误] 无法启动 PowerShell：" + ex.Message);
                Console.WriteLine("按回车退出…");
                Console.ReadLine();
                return 3;
            }
            finally
            {
                try { File.Delete(tmp); } catch { }
            }
        }

        static bool IsAdmin()
        {
            using (var identity = WindowsIdentity.GetCurrent())
            {
                var principal = new WindowsPrincipal(identity);
                return principal.IsInRole(WindowsBuiltInRole.Administrator);
            }
        }
    }
}
