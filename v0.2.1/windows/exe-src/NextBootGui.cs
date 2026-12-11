using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Security.Principal;
using System.Text;
using System.Windows.Forms;

namespace NextBootGui
{
    internal class BootItem
    {
        internal int Num;
        internal string Label;
        internal string Value;
        internal bool IsCurrent;
    }

    internal class Program
    {
        static string ps1Temp = null;

        [STAThread]
        static int Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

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
                    MessageBox.Show("需要管理员权限；UAC 提权被取消或失败。", "NextBoot",
                        MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return 1;
                }
            }

            try
            {
                ps1Temp = ExtractPs1();
                Application.Run(new MainForm(ps1Temp));
                return 0;
            }
            catch (Exception ex)
            {
                try { MessageBox.Show("启动失败：" + ex.Message, "NextBoot", MessageBoxButtons.OK, MessageBoxIcon.Error); }
                catch { Console.WriteLine("[错误] " + ex.Message); }
                return 3;
            }
            finally
            {
                // 任何退出路径（关闭按钮、Alt+F4、异常）都再显式卸载一次。
                // Windows 下临时分配的 ESP 盘符跨重启保留，绝不能留给下一次启动。
                try { if (ps1Temp != null) RunPs1(ps1Temp, "app-cleanup"); } catch { }
                try { if (ps1Temp != null) File.Delete(ps1Temp); } catch { }
            }
        }

        static bool IsAdmin()
        {
            using (var identity = WindowsIdentity.GetCurrent())
                return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
        }

        static string ExtractPs1()
        {
            string ps1;
            using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("NextBootGui.refind-next.ps1"))
            {
                if (stream == null) throw new Exception("内嵌脚本资源丢失。");
                using (var reader = new StreamReader(stream)) ps1 = reader.ReadToEnd();
            }
            string tmp = Path.Combine(Path.GetTempPath(), "nextboot-gui-" + Guid.NewGuid().ToString("N") + ".ps1");
            File.WriteAllText(tmp, ps1, new UTF8Encoding(true));
            return tmp;
        }

        // 调用 ps1 子命令，返回 stdout（Write-Output 的内容）
        internal static string RunPs1(string ps1Path, params string[] args)
        {
            var sbArgs = new StringBuilder("-NoProfile -ExecutionPolicy Bypass -File \"" + ps1Path + "\"");
            foreach (var a in args) sbArgs.Append(" \"").Append(a).Append("\"");
            var psi = new ProcessStartInfo
            {
                FileName = "powershell.exe",
                Arguments = sbArgs.ToString(),
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true
            };
            var proc = Process.Start(psi);
            // 死锁修复：stdout 与 stderr 必须并行读取。
            // 旧写法先 ReadToEnd(stdout) 再 ReadToEnd(stderr)，一旦子进程往 stderr
            // 写入超过管道缓冲区（ps1 里大量 Write-Host 走 stderr），子进程阻塞在
            // 写 stderr、父进程死等 stdout 结束 —— UI 线程永久冻结，表现为
            // “点按钮后卡住”，且 finally 里的 app-cleanup 清理也走不完。
            // 用后台线程并行读 stderr（.NET 4.0 没有 ReadToEndAsync，故用 Thread）。
            string errText = null;
            var errThread = new System.Threading.Thread(() =>
            {
                try { errText = proc.StandardError.ReadToEnd(); }
                catch { errText = null; }
            });
            errThread.IsBackground = true;
            errThread.Start();
            string outText = null;
            try { outText = proc.StandardOutput.ReadToEnd(); }
            finally
            {
                proc.WaitForExit();
                errThread.Join();
            }
            if (!string.IsNullOrEmpty(errText)) outText += "\n" + errText;
            return outText;
        }

        internal static List<BootItem> ParseList(string text)
        {
            var list = new List<BootItem>();
            foreach (var raw in text.Replace("\r\n", "\n").Split('\n'))
            {
                var line = raw.TrimEnd('\r');
                if (line.Length == 0) continue;
                var parts = line.Split('\t');
                if (parts.Length < 4) continue;
                int num;
                if (!int.TryParse(parts[0], out num)) continue;
                bool cur = parts[3].Trim() == "1";
                list.Add(new BootItem { Num = num, Label = parts[1], Value = parts[2], IsCurrent = cur });
            }
            return list;
        }
    }

    internal class MainForm : Form
    {
        readonly string ps1Path;
        readonly ListBox list;
        readonly Label status;
        readonly Button btnSet, btnReboot, btnRefresh, btnCapture, btnDelete, btnStatus, btnExit;
        List<BootItem> items = new List<BootItem>();

        internal MainForm(string path)
        {
            ps1Path = path;
            Text = "NextBoot — rEFInd 下次启动";
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(520, 500);
            ClientSize = new Size(560, 500);
            Font = new Font("Microsoft YaHei", 9F);

            var tip = new Label
            {
                Text = "选择下次开机进入的系统（默认高亮当前启动项）：",
                Left = 20, Top = 18, Width = 520, Height = 24
            };
            Controls.Add(tip);

            list = new ListBox { Left = 20, Top = 48, Width = 520, Height = 230 };
            Controls.Add(list);

            status = new Label
            {
                Text = "", Left = 20, Top = 290, Width = 520, Height = 48,
                ForeColor = Color.DimGray
            };
            Controls.Add(status);

            btnSet = Btn("仅设置下次启动", 20, 348, 165);
            btnReboot = Btn("设置并立即重启", 195, 348, 165);
            btnRefresh = Btn("刷新列表", 370, 348, 165);
            btnCapture = Btn("捕获当前启动项", 20, 390, 165);
            btnDelete = Btn("删除自定义记录", 195, 390, 165);
            btnStatus = Btn("查看状态", 370, 390, 165);
            btnExit = Btn("退出", 195, 435, 165);

            btnSet.Click += (s, e) => DoSet(false);
            btnReboot.Click += (s, e) => DoSet(true);
            btnRefresh.Click += (s, e) => Reload();
            btnCapture.Click += (s, e) => DoCapture();
            btnDelete.Click += (s, e) => DoDelete();
            btnStatus.Click += (s, e) => ShowInfo(Program.RunPs1(ps1Path, "app-status"), "当前状态");
            btnExit.Click += (s, e) => Close();

            Reload();
        }

        Button Btn(string text, int left, int top, int width)
        {
            var b = new Button { Text = text, Left = left, Top = top, Width = width, Height = 34 };
            Controls.Add(b);
            return b;
        }

        void Reload()
        {
            items = Program.ParseList(Program.RunPs1(ps1Path, "app-list"));
            list.Items.Clear();
            int def = -1;
            for (int i = 0; i < items.Count; i++)
            {
                list.Items.Add(items[i].Label);
                if (items[i].IsCurrent && def < 0) def = i;
            }
            if (def >= 0) list.SelectedIndex = def;
            else if (items.Count > 0) list.SelectedIndex = 0;
            status.Text = items.Count == 0
                ? "没有找到 rEFInd 启动项，请检查 ESP 上的配置。"
                : "找到 " + items.Count + " 个启动项" + (def >= 0 ? "，已高亮当前项。" : "。");
        }

        BootItem Selected()
        {
            if (list.SelectedIndex < 0 || list.SelectedIndex >= items.Count) return null;
            return items[list.SelectedIndex];
        }

        void DoSet(bool reboot)
        {
            var it = Selected();
            if (it == null) { ShowInfo("请先选择一个启动项。", "NextBoot"); return; }
            if (reboot)
            {
                var confirm = MessageBox.Show(this,
                    "将设置下次启动进入：\n" + it.Value + "\n\n并立即重启。确定吗？",
                    "确认重启", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
                if (confirm != DialogResult.Yes) return;
            }
            string res = Program.RunPs1(ps1Path, "app-set", it.Num.ToString(), "--reboot=" + (reboot ? "1" : "0"));
            status.Text = "已设置：" + it.Value;
            if (reboot)
            {
                if (res.Contains("ERR:卸载"))
                {
                    ShowInfo("EFI 分区盘符卸载失败，已取消重启。请关闭占用该盘符的程序后重试。\n\n" + res.Trim(), "取消重启");
                    status.Text = "卸载失败，已取消重启";
                    return;
                }
                // app-set 内部已在 shutdown 之前卸载；这里再兜底一次，防止任何
                // 路径把 EFI 分区盘符带进重启后的系统。
                try { Program.RunPs1(ps1Path, "app-cleanup"); } catch { }
                status.Text = "已设置并卸载 EFI 临时盘符，即将重启…";
            }
            else ShowInfo("已设置下次启动进入：\n" + it.Value + "\n\n" + res.Trim(), "NextBoot");
        }

        void DoCapture()
        {
            var alias = Prompt("给当前启动项取个名字（可留空，直接用标题）：", "捕获当前启动项");
            if (alias == null) return;
            string res = Program.RunPs1(ps1Path, "app-capture", alias);
            ShowInfo(res.Trim(), "捕获结果");
            Reload();
        }

        void DoDelete()
        {
            string cfg = Program.RunPs1(ps1Path, "app-config-list");
            if (string.IsNullOrWhiteSpace(cfg))
            {
                ShowInfo("当前没有自定义记录。", "删除记录");
                return;
            }
            var sel = Prompt("输入要删除的编号（或 all 全部删除，回车取消）：\n\n" + cfg, "删除自定义记录");
            if (string.IsNullOrEmpty(sel)) return;
            string res = Program.RunPs1(ps1Path, "app-delete", sel);
            ShowInfo(res.Trim(), "删除结果");
            Reload();
        }

        string Prompt(string text, string caption)
        {
            var dlg = new Form
            {
                Text = caption, StartPosition = FormStartPosition.CenterParent,
                ClientSize = new Size(460, 240), FormBorderStyle = FormBorderStyle.FixedDialog,
                MinimizeBox = false, MaximizeBox = false, ShowInTaskbar = false
            };
            var lbl = new Label { Text = text, Left = 16, Top = 14, Width = 428, Height = 120 };
            var input = new TextBox { Left = 16, Top = 140, Width = 428, Height = 24 };
            var ok = new Button { Text = "确定", Left = 260, Top = 185, Width = 88, Height = 30, DialogResult = DialogResult.OK };
            var cancel = new Button { Text = "取消", Left = 356, Top = 185, Width = 88, Height = 30, DialogResult = DialogResult.Cancel };
            dlg.Controls.Add(lbl); dlg.Controls.Add(input); dlg.Controls.Add(ok); dlg.Controls.Add(cancel);
            dlg.AcceptButton = ok; dlg.CancelButton = cancel;
            return dlg.ShowDialog(this) == DialogResult.OK ? input.Text : null;
        }

        void ShowInfo(string text, string caption)
        {
            MessageBox.Show(this, string.IsNullOrWhiteSpace(text) ? "(无输出)" : text.Trim(),
                caption, MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
    }
}
