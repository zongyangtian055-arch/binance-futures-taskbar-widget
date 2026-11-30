Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

$settingsDir = Join-Path $env:LOCALAPPDATA 'BinanceTaskbarWidget'
[void][System.IO.Directory]::CreateDirectory($settingsDir)
$showSignalPath = Join-Path $settingsDir 'show.signal'
$createdMutex = $false
$instanceMutex = [System.Threading.Mutex]::new($true, 'Local\BinanceFuturesTaskbarWidget', [ref]$createdMutex)
if (-not $createdMutex) {
    [System.IO.File]::WriteAllText($showSignalPath, 'show')
    $instanceMutex.Dispose()
    return
}

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class TaskbarNative {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool ReleaseCapture();
    [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, int m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr insertAfter, int x, int y, int w, int height, uint flags);
}
'@

$settingsPath = Join-Path $settingsDir 'coin.txt'
$script:symbol = 'ETH'
if (Test-Path -LiteralPath $settingsPath) {
    $savedSymbol = (Get-Content -LiteralPath $settingsPath -Raw).Trim()
    if ($savedSymbol -in @('BTC', 'ETH')) { $script:symbol = $savedSymbol }
}
$script:lastGood = $null
$script:nextUpdate = [datetime]::MinValue
$script:request = $null
$script:requestedSymbol = $null
$script:manualPosition = $false
$script:mouseDownPoint = [System.Drawing.Point]::Empty
$script:dragging = $false
$script:nextRaise = [datetime]::MinValue
$client = [System.Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(10)
$client.DefaultRequestHeaders.UserAgent.ParseAdd('WindowsCryptoPriceWidget/1.0')

$form = [System.Windows.Forms.Form]::new()
$form.Text = 'BTC / ETH Price'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = [System.Drawing.Color]::FromArgb(28, 29, 32)
$form.Size = [System.Drawing.Size]::new(250, 38)
$label = [System.Windows.Forms.Label]::new()
$label.Dock = [System.Windows.Forms.DockStyle]::Fill
$label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$label.ForeColor = [System.Drawing.Color]::White
$label.Font = [System.Drawing.Font]::new('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
$label.Cursor = [System.Windows.Forms.Cursors]::Hand
$label.Text = $script:symbol + '  ...'
$form.Controls.Add($label)
$tip = [System.Windows.Forms.ToolTip]::new()
$tip.SetToolTip($label, "左键切换 BTC / ETH；右键打开菜单；拖动可调整位置。`n币安 USDT 永续合约最新成交价和滚动 24 小时涨跌幅，约 2 秒刷新。")

$menu = [System.Windows.Forms.ContextMenuStrip]::new()
$switchItem = $menu.Items.Add('切换 BTC / ETH')
$refreshItem = $menu.Items.Add('立即刷新')
$resetItem = $menu.Items.Add('回到任务栏左侧')
[void]$menu.Items.Add('-')
$exitItem = $menu.Items.Add('退出')
$label.ContextMenuStrip = $menu
$form.ContextMenuStrip = $menu

function Move-ToTaskbar {
    $handle = [TaskbarNative]::FindWindow('Shell_TrayWnd', $null)
    $rect = [TaskbarNative+RECT]::new()
    if ($handle -ne [IntPtr]::Zero -and [TaskbarNative]::GetWindowRect($handle, [ref]$rect)) {
        $taskWidth = $rect.Right - $rect.Left
        $taskHeight = $rect.Bottom - $rect.Top
        if ($taskWidth -gt $taskHeight) {
            $form.Location = [System.Drawing.Point]::new($rect.Left + 2, $rect.Top + [Math]::Max(0, [int](($taskHeight - $form.Height) / 2)))
        } else {
            $form.Location = [System.Drawing.Point]::new($rect.Left, $rect.Top + 2)
        }
    } else {
        $area = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $form.Location = [System.Drawing.Point]::new($area.Left, $area.Bottom - $form.Height)
    }
}
function Start-PriceRequest {
    if ($null -ne $script:request) { return }
    $script:requestedSymbol = $script:symbol
    $url = 'https://fapi.binance.com/fapi/v1/ticker/24hr?symbol={0}USDT' -f $script:requestedSymbol
    $script:request = $client.GetStringAsync($url)
    $script:nextUpdate = [datetime]::Now.AddSeconds(2)
}
function Show-WidgetOnTop {
    if (-not $form.Visible) { $form.Show() }
    [void][TaskbarNative]::SetWindowPos($form.Handle, [IntPtr](-1), 0, 0, 0, 0, 0x13)
}
function Switch-Coin {
    if ($script:symbol -eq 'BTC') { $script:symbol = 'ETH' } else { $script:symbol = 'BTC' }
    [System.IO.File]::WriteAllText($settingsPath, $script:symbol)
    $label.Text = $script:symbol + '  ...'
    $label.ForeColor = [System.Drawing.Color]::White
    $script:nextUpdate = [datetime]::MinValue
}
$switchItem.Add_Click({ Switch-Coin })
$refreshItem.Add_Click({ $script:nextUpdate = [datetime]::MinValue })
$resetItem.Add_Click({ $script:manualPosition = $false; Move-ToTaskbar })
$exitItem.Add_Click({ $form.Close() })
$label.Add_MouseDown({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        $script:mouseDownPoint = [System.Windows.Forms.Cursor]::Position
        $script:dragging = $false
    }
})
$label.Add_MouseMove({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left -and -not $script:dragging) {
        $p = [System.Windows.Forms.Cursor]::Position
        if ([Math]::Abs($p.X - $script:mouseDownPoint.X) -gt 5 -or [Math]::Abs($p.Y - $script:mouseDownPoint.Y) -gt 5) {
            $script:dragging = $true
            $script:manualPosition = $true
            [void][TaskbarNative]::ReleaseCapture()
            [void][TaskbarNative]::SendMessage($form.Handle, 0xA1, [IntPtr]2, [IntPtr]::Zero)
        }
    }
})
$label.Add_MouseUp({
    if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left -and -not $script:dragging) { Switch-Coin }
})
$timer = [System.Windows.Forms.Timer]::new()
$timer.Interval = 500
$timer.Add_Tick({
    if (Test-Path -LiteralPath $showSignalPath) {
        Remove-Item -LiteralPath $showSignalPath -Force -ErrorAction SilentlyContinue
        $script:manualPosition = $false
        Move-ToTaskbar
        Show-WidgetOnTop
    }
    if ($null -ne $script:request -and $script:request.IsCompleted) {
        try {
            $response = $script:request.GetAwaiter().GetResult() | ConvertFrom-Json
            if ($script:requestedSymbol -eq $script:symbol) {
                $amount = [decimal]::Parse([string]$response.lastPrice, [System.Globalization.CultureInfo]::InvariantCulture)
                $change = [decimal]::Parse([string]$response.priceChangePercent, [System.Globalization.CultureInfo]::InvariantCulture)
                $sign = if ($change -gt 0) { '+' } else { '' }
                $label.Text = '{0} {1:N2} {2}{3:N2}%' -f $script:symbol, $amount, $sign, $change
                if ($change -gt 0) { $label.ForeColor = [System.Drawing.Color]::FromArgb(14, 203, 129) }
                elseif ($change -lt 0) { $label.ForeColor = [System.Drawing.Color]::FromArgb(246, 70, 93) }
                else { $label.ForeColor = [System.Drawing.Color]::White }
                $script:lastGood = [datetime]::Now
                $tip.SetToolTip($label, ("币安 {0}USDT 永续合约：最新成交价和滚动 24 小时涨跌幅。`n约 2 秒刷新，更新于 {1:HH:mm:ss}。`n左键切换，右键打开菜单，拖动可调整位置。" -f $script:symbol, $script:lastGood))
            }
        } catch {
            if ($script:requestedSymbol -eq $script:symbol) {
                $label.ForeColor = [System.Drawing.Color]::Orange
                if ($null -eq $script:lastGood -or $label.Text -like '*...') { $label.Text = $script:symbol + '  离线' }
                $tip.SetToolTip($label, '价格更新失败，请检查网络。橙色表示当前价格可能已过期；右键可重试。')
            }
        }
        $script:request = $null
    }
    if ($null -eq $script:request -and [datetime]::Now -ge $script:nextUpdate) { Start-PriceRequest }
    if (-not $script:manualPosition) { Move-ToTaskbar }
    if ([datetime]::Now -ge $script:nextRaise) {
        Show-WidgetOnTop
        $script:nextRaise = [datetime]::Now.AddSeconds(3)
    }
})
$form.Add_Shown({ Move-ToTaskbar; Show-WidgetOnTop; $timer.Start(); Start-PriceRequest })
$form.Add_FormClosed({ $timer.Stop(); $timer.Dispose(); $client.Dispose(); $tip.Dispose(); $instanceMutex.ReleaseMutex(); $instanceMutex.Dispose() })
[System.Windows.Forms.Application]::Run($form)
