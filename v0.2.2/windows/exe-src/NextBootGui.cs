using System;
using System.Collections.Generic;
using System.ComponentModel;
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
                // 窗口此时已关闭，这里同步执行不会造成界面“无响应”；RunPs1 内部有超时保护。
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

        // 调用 ps1 子命令，返回 stdout（Write-Output 的内容）+ 提示信息（stderr）。
        // 本方法只允许在后台线程调用（MainForm.StartPs）；UI 线程直接调用会让窗口冻结。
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
            using (var proc = new Process { StartInfo = psi })
            {
                var outSb = new StringBuilder();
                var errSb = new StringBuilder();
                // 两个输出流都用事件异步排空：旧版先把 stdout ReadToEnd 再读 stderr，
                // stderr 写满管道时会互等死锁；这里从根上避免。
                proc.OutputDataReceived += (s, e) => { if (e.Data != null) lock (outSb) outSb.AppendLine(e.Data); };
                proc.ErrorDataReceived += (s, e) => { if (e.Data != null) lock (errSb) errSb.AppendLine(e.Data); };
                if (!proc.Start()) return "ERR:无法启动 PowerShell。";
                proc.BeginOutputReadLine();
                proc.BeginErrorReadLine();
                // 超时保险：正常 ps1 秒级完成；万一卡住（如 WMI 挂起），60 秒后强杀，
                // 绝不把后台线程永久挂住。旧版 WaitForExit() 无超时，是“无响应”的另一来源。
                if (!proc.WaitForExit(60000))
                {
                    try { proc.Kill(); } catch { }
                    try { proc.WaitForExit(5000); } catch { }
                }
                // 无参 WaitForExit 会等待异步输出事件处理完（MSDN 要求）。
                try { proc.WaitForExit(); } catch { }
                string outText = outSb.ToString();
                string errText = errSb.ToString();
                if (!string.IsNullOrEmpty(errText)) outText += "\n" + errText;
                return outText;
            }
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
        readonly BackgroundWorker worker;
        List<BootItem> items = new List<BootItem>();
        PsRequest pending;

        sealed class PsRequest
        {
            internal string[] Args;
            internal string BusyText;
            internal Action<string> Done;
            internal PsRequest(string[] args, string busyText, Action<string> done)
            {
                Args = args; BusyText = busyText; Done = done;
            }
        }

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
            btnStatus.Click += (s, e) => ShowStatus();
            btnExit.Click += (s, e) => Close();

            worker = new BackgroundWorker();
            worker.DoWork += Worker_DoWork;
            worker.RunWorkerCompleted += Worker_Completed;

            Reload();
        }

        Button Btn(string text, int left, int top, int width)
        {
            var b = new Button { Text = text, Left = left, Top = top, Width = width, Height = 34 };
            Controls.Add(b);
            return b;
        }

        void SetBusy(bool busy, string text)
        {
            btnSet.Enabled = !busy;
            btnReboot.Enabled = !busy;
            btnRefresh.Enabled = !busy;
            btnCapture.Enabled = !busy;
            btnDelete.Enabled = !busy;
            btnStatus.Enabled = !busy;
            btnExit.Enabled = !busy;
            list.Enabled = !busy;
            Cursor = busy ? Cursors.WaitCursor : Cursors.Default;
            if (text != null) status.Text = text;
        }

        // 唯一的 ps1 入口：后台执行，完成回到 UI 线程更新控件；期间按钮禁用防重入。
        void StartPs(string[] args, string busyText, Action<string> done)
        {
            if (worker.IsBusy) return;
            pending = new PsRequest(args, busyText, done);
            SetBusy(true, busyText);
            Application.DoEvents();   // 让“正在…”立刻重绘，用户看得到进度
            worker.RunWorkerAsync(pending);
        }

        void Worker_DoWork(object sender, DoWorkEventArgs e)
        {
            e.Result = Program.RunPs1(ps1Path, ((PsRequest)e.Argument).Args);
        }

        void Worker_Completed(object sender, RunWorkerCompletedEventArgs e)
        {
            SetBusy(false, null);
            var req = pending;
            pending = null;
            if (req == null) return;
            if (e.Error != null)
            {
                ShowInfo("操作失败：" + e.Error.Message, "NextBoot");
                return;
            }
            req.Done((string)e.Result ?? "");
        }

        void Reload()
        {
            StartPs(new[] { "app-list" }, "正在读取启动项…", text =>
            {
                items = Program.ParseList(text);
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
            });
        }

        void ShowStatus()
        {
            StartPs(new[] { "app-status" }, "正在读取状态…",
                res => ShowInfo(res, "当前状态"));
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
            StartPs(new[] { "app-set", it.Num.ToString(), "--reboot=" + (reboot ? "1" : "0") },
                "正在设置…", res =>
                {
                    status.Text = "已设置：" + it.Value;
                    if (reboot)
                    {
                        if (res.Contains("ERR:卸载"))
                        {
                            ShowInfo("EFI 分区盘符卸载失败，已取消重启。请关闭占用该盘符的程序后重试。\n\n" + res.Trim(), "取消重启");
                            status.Text = "卸载失败，已取消重启";
                            return;
                        }
                        // ps1 的 app-set 在重启前已显式卸载，Invoke-AppCommand 的 finally
                        // 也会兜底卸载；这里不再额外跑一次 app-cleanup，避免重复开销。
                        status.Text = "已设置并卸载 EFI 临时盘符，即将重启…";
                    }
                    else ShowInfo("已设置下次启动进入：\n" + it.Value + "\n\n" + res.Trim(), "NextBoot");
                });
        }

        void DoCapture()
        {
            var alias = Prompt("给当前启动项取个名字（可留空，直接用标题）：", "捕获当前启动项");
            if (alias == null) return;
            StartPs(new[] { "app-capture", alias }, "正在捕获…", res =>
            {
                ShowInfo(res.Trim(), "捕获结果");
                Reload();
            });
        }

        void DoDelete()
        {
            StartPs(new[] { "app-config-list" }, "正在读取自定义记录…", cfg =>
            {
                if (string.IsNullOrWhiteSpace(cfg))
                {
                    ShowInfo("当前没有自定义记录。", "删除记录");
                    return;
                }
                var sel = Prompt("输入要删除的编号（或 all 全部删除，回车取消）：\n\n" + cfg, "删除自定义记录");
                if (string.IsNullOrEmpty(sel)) return;
                StartPs(new[] { "app-delete", sel }, "正在删除…", res =>
                {
                    ShowInfo(res.Trim(), "删除结果");
                    Reload();
                });
            });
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
