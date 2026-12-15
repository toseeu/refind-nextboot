-- 普通权限下先弹的主菜单：不读任何 EFI 文件，所以此时不需要密码。
set ans to display dialog "NextBoot — rEFInd 下次启动" & return & return & ¬
    "后续需要输入管理员密码：用于挂载 EFI 系统分区，并写入下次启动设置。" & return & return & ¬
    "选择要做什么：" buttons {"取消", "更多设置", "设置下次启动"} default button "设置下次启动" ¬
    with title "NextBoot" with icon note
return button returned of ans
