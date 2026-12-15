-- NextBoot.app 工作流（root 上下文，密码框只弹一次）
-- 主菜单 -> 设置下次启动 / 更多设置（捕获当前项、命名、状态、删除记录）
-- pyPath 由 launch 把本 App 的 Resources 目录作为第 2 个参数传入，
-- 因此 App 装在 /Applications 还是 ~/Applications 都能用，不写死安装位置。
property pyBin : "/usr/bin/python3"
global pyPath

on run argv
    -- launch 已先在普通权限下问过要做什么，这里已经提权，直接进对应流程
    set mode to "boot"
    if (count of argv) > 0 then set mode to item 1 of argv
    if (count of argv) > 1 then
        set pyPath to (item 2 of argv) & "/refind-next.py"
    else
        -- 兼容直接双击 workflow.scpt 的情况：从脚本自身位置推导
        set scriptPath to POSIX path of (path to me)
        if scriptPath ends with "/workflow.scpt" then
            set pyPath to text 1 thru -((length of "/workflow.scpt") + 1) of scriptPath & "/refind-next.py"
        else
            error "无法确定 refind-next.py 的位置，请从 NextBoot.app 启动。"
        end if
    end if
    if mode is "more" then
        my moreSettings()
    else
        my chooseBoot()
    end if
end run

on chooseBoot()
    -- 1) 读取启动项：编号 / 显示名 / 真实标题 / 是否当前启动项
    set raw to do shell script pyBin & " " & quoted form of pyPath & " app-list"
    set labels to {}
    set nums to {}
    set marks to {}
    repeat with ln in (paragraphs of raw)
        set ln to contents of ln
        if ln is not "" then
            set AppleScript's text item delimiters to tab
            set parts to text items of ln
            set AppleScript's text item delimiters to ""
            if (count of parts) >= 3 then
                set end of nums to item 1 of parts
                set end of labels to item 2 of parts
                if (count of parts) >= 4 then
                    set end of marks to item 4 of parts
                else
                    set end of marks to "0"
                end if
            end if
        end if
    end repeat

    if (count of labels) is 0 then
        display dialog "没有找到 rEFInd 启动项。请检查 ESP 上的配置。" buttons {"好"} default button 1 with icon caution
        return false
    end if

    -- 2) 默认高亮当前启动项（不是第一项 WIN）
    set defaultLabel to item 1 of labels
    repeat with i from 1 to count of labels
        if (item i of marks) is "1" then
            set defaultLabel to item i of labels
            exit repeat
        end if
    end repeat

    set chosen to choose from list labels with prompt "选择下次启动进入的系统（默认高亮当前启动项）：" ¬
        default items {defaultLabel} OK button name "选择" cancel button name "返回"
    if chosen is false then return false
    set chosenLabel to item 1 of chosen

    set chosenNum to ""
    repeat with i from 1 to count of labels
        if (item i of labels) is chosenLabel then
            set chosenNum to item i of nums
            exit repeat
        end if
    end repeat

    -- 3) 是否立即重启
    set ans to display dialog "已选择：" & chosenLabel & return & return & "是否设置后立即重启？" ¬
        buttons {"仅设置", "设置并重启"} default button "设置并重启" with icon note
    set doReboot to (button returned of ans is "设置并重启")

    -- 4) 写入（+可选重启）
    set rebit to "0"
    if doReboot then set rebit to "1"
    set out to do shell script pyBin & " " & quoted form of pyPath & " app-set " & quoted form of chosenNum & " --reboot=" & rebit

    if not doReboot then
        display dialog "已设置下次启动进入：" & chosenLabel & return & return & out buttons {"好"} default button 1
    end if
    return false
end chooseBoot

on moreSettings()
    repeat
        set c to choose from list {"捕获当前启动项", "查看当前状态", "查看自定义记录", "删除自定义记录", "返回主菜单"} ¬
            with prompt "更多设置：" default items {"返回主菜单"} OK button name "确定" cancel button name "返回"
        if c is false then return
        set op to item 1 of c

        if op is "捕获当前启动项" then
            set ans to display dialog "给当前启动项取个名字（可留空，直接用标题）：" ¬
                default answer "" buttons {"取消", "确定"} default button "确定"
            if button returned of ans is "确定" then
                set aliasName to text returned of ans
                set out to do shell script pyBin & " " & quoted form of pyPath & " app-capture " & quoted form of aliasName
                display dialog out buttons {"好"} default button 1
            end if

        else if op is "查看当前状态" then
            set out to do shell script pyBin & " " & quoted form of pyPath & " app-status"
            display dialog out buttons {"好"} default button 1

        else if op is "查看自定义记录" then
            set raw to do shell script pyBin & " " & quoted form of pyPath & " app-config-list"
            set lines to paragraphs of raw
            set disp to ""
            repeat with ln in lines
                set ln to contents of ln
                if ln is not "" then
                    set AppleScript's text item delimiters to tab
                    set parts to text items of ln
                    set AppleScript's text item delimiters to ""
                    if (count of parts) >= 3 then
                        set disp to disp & (item 1 of parts) & ") " & (item 2 of parts) & " → " & (item 3 of parts) & return
                    end if
                end if
            end repeat
            if disp is "" then
                set disp to "当前没有自定义记录。"
            end if
            display dialog disp buttons {"好"} default button 1

        else if op is "删除自定义记录" then
            set raw to do shell script pyBin & " " & quoted form of pyPath & " app-config-list"
            set lines to paragraphs of raw
            set opts to {}
            set nums to {}
            repeat with ln in lines
                set ln to contents of ln
                if ln is not "" then
                    set AppleScript's text item delimiters to tab
                    set parts to text items of ln
                    set AppleScript's text item delimiters to ""
                    if (count of parts) >= 3 then
                        set end of nums to item 1 of parts
                        set end of opts to (item 1 of parts) & ") " & (item 2 of parts) & " → " & (item 3 of parts)
                    end if
                end if
            end repeat
            if (count of opts) is 0 then
                display dialog "当前没有自定义记录。" buttons {"好"} default button 1
            else
                set end of opts to "全部删除"
                set end of opts to "返回"
                set c2 to choose from list opts with prompt "选择要删除的记录：" default items {"返回"}
                if c2 is not false then
                    set picked to item 1 of c2
                    if picked is "返回" then
                        -- 什么都不做
                    else if picked is "全部删除" then
                        set out to do shell script pyBin & " " & quoted form of pyPath & " app-delete all"
                        display dialog out buttons {"好"} default button 1
                    else
                        set AppleScript's text item delimiters to ") "
                        set pp to text items of picked
                        set AppleScript's text item delimiters to ""
                        set out to do shell script pyBin & " " & quoted form of pyPath & " app-delete " & quoted form of (item 1 of pp)
                        display dialog out buttons {"好"} default button 1
                    end if
                end if
            end if

        else if op is "返回主菜单" then
            return
        end if
    end repeat
end moreSettings
