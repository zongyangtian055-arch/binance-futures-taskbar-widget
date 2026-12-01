Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$script:appVersion = '1.2.2'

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

$settingsPath = Join-Path $settingsDir 'settings.json'
$legacyPath = Join-Path $settingsDir 'coin.txt'
$script:selected = @('ETHUSDT', 'BTCUSDT')
$script:visibleCount = 2
$script:savedPosition = $null
try {
    if (Test-Path -LiteralPath $settingsPath) {
        $saved = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (@($saved.symbols).Count -ge 2 -and $saved.symbols[0] -match '^[A-Z0-9]+USDT$' -and $saved.symbols[1] -match '^[A-Z0-9]+USDT$') { $script:selected = @($saved.symbols[0], $saved.symbols[1]) }
        if ([int]$saved.visibleCount -in @(1,2)) { $script:visibleCount = [int]$saved.visibleCount }
        if ($null -ne $saved.x -and $null -ne $saved.y) { $script:savedPosition = [System.Drawing.Point]::new([int]$saved.x,[int]$saved.y) }
    } elseif (Test-Path -LiteralPath $legacyPath) {
        $old = (Get-Content -LiteralPath $legacyPath -Raw).Trim()
        if ($old -in @('ETH','BTC')) { $script:selected[0] = $old + 'USDT'; $script:selected[1] = if ($old -eq 'ETH') { 'BTCUSDT' } else { 'ETHUSDT' } }
    }
} catch { }
$script:manualPosition = $false
$script:mouseDownPoint = [System.Drawing.Point]::Empty
$script:dragging = $false
$script:nextRaise = [datetime]::MinValue
$script:nextRanking = [datetime]::MinValue
$script:rankTasks = $null
$script:cryptoRanking = @()
$script:stockRanking = @()
$script:rankingStatus = '排行正在加载'
$client = [System.Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(15)
$client.DefaultRequestHeaders.UserAgent.ParseAdd('WindowsCryptoPriceWidget/2.0')

$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Binance Futures Price'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = [System.Drawing.Color]::FromArgb(28,29,32)
$form.Size = [System.Drawing.Size]::new(460,38)
$tip = [System.Windows.Forms.ToolTip]::new()
$script:slots = @()
for ($i = 0; $i -lt 2; $i++) {
    $label = [System.Windows.Forms.Label]::new()
    $label.Location = [System.Drawing.Point]::new(($i * 230),0)
    $label.Size = [System.Drawing.Size]::new(230,38)
    $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $label.ForeColor = [System.Drawing.Color]::White
    $label.Font = [System.Drawing.Font]::new('Segoe UI',9,[System.Drawing.FontStyle]::Bold)
    $label.Cursor = [System.Windows.Forms.Cursors]::Hand
    $label.Tag = $i
    $label.Text = $script:selected[$i].Replace('USDT','') + ' ...'
    $form.Controls.Add($label)
    $script:slots += [PSCustomObject]@{ label=$label; task=$null; requested=''; next=[datetime]::MinValue; lastGood=$null }
}

$context = [System.Windows.Forms.ContextMenuStrip]::new()
$script:symbolMenu = [System.Windows.Forms.ContextMenuStrip]::new()
$oneItem = $context.Items.Add('只显示一组')
$twoItem = $context.Items.Add('显示两组')
$refreshItem = $context.Items.Add('刷新行情与排行')
$resetItem = $context.Items.Add('回到屏幕顶部居中')
[void]$context.Items.Add('-')
$versionItem = $context.Items.Add(('版本 v{0}' -f $script:appVersion))
$versionItem.Enabled = $false
$exitItem = $context.Items.Add('退出')
foreach ($slot in $script:slots) { $slot.label.ContextMenuStrip = $context }
$form.ContextMenuStrip = $context

function Save-Settings {
    $x=$null; $y=$null
    if ($script:manualPosition) { $x=$form.Location.X; $y=$form.Location.Y }
    @{ symbols=@($script:selected); visibleCount=$script:visibleCount; x=$x; y=$y } | ConvertTo-Json -Compress | Set-Content -LiteralPath $settingsPath -Encoding UTF8
}
function Update-Size {
    $script:slots[1].label.Visible = ($script:visibleCount -eq 2)
    $form.Size = [System.Drawing.Size]::new((230 * $script:visibleCount),38)
    $oneItem.Checked = ($script:visibleCount -eq 1)
    $twoItem.Checked = ($script:visibleCount -eq 2)
}
function Move-ToScreenTop {
    $area=[System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $form.Location=[System.Drawing.Point]::new(($area.Left+[Math]::Max(0,[int](($area.Width-$form.Width)/2))),$area.Top)
}
function Test-VisiblePosition($location) {
    $bounds=[System.Drawing.Rectangle]::new($location,$form.Size)
    foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
        if ($screen.WorkingArea.Contains($bounds)) { return $true }
    }
    return $false
}
function Show-WidgetOnTop {
    if (-not $form.Visible) { $form.Show() }
    [void][TaskbarNative]::SetWindowPos($form.Handle,[IntPtr](-1),0,0,0,0,0x13)
}
function Start-PriceRequest($index) {
    $slot=$script:slots[$index]
    if ($null -ne $slot.task) { return }
    $slot.requested=$script:selected[$index]
    $slot.task=$client.GetStringAsync(('https://fapi.binance.com/fapi/v1/ticker/24hr?symbol={0}' -f $slot.requested))
    $slot.next=[datetime]::Now.AddSeconds(2)
}
function Start-RankRequests {
    if ($null -ne $script:rankTasks) { return }
    $script:rankTasks = @{
        info=$client.GetStringAsync('https://fapi.binance.com/fapi/v1/exchangeInfo')
        tickers=$client.GetStringAsync('https://fapi.binance.com/fapi/v1/ticker/24hr')
        nasdaq=$client.GetStringAsync('https://www.nasdaqtrader.com/dynamic/SymDir/nasdaqlisted.txt')
        other=$client.GetStringAsync('https://www.nasdaqtrader.com/dynamic/SymDir/otherlisted.txt')
    }
    $script:nextRanking=[datetime]::Now.AddSeconds(30)
}
function Finish-RankRequests {
    $tasks=$script:rankTasks
    if ($null -eq $tasks -or @($tasks.Values | Where-Object { -not $_.IsCompleted }).Count -gt 0) { return }
    try {
        $exchange=$tasks.info.GetAwaiter().GetResult() | ConvertFrom-Json
        $tickers=$tasks.tickers.GetAwaiter().GetResult() | ConvertFrom-Json
        $nasdaq=$tasks.nasdaq.GetAwaiter().GetResult() | ConvertFrom-Csv -Delimiter '|'
        $other=$tasks.other.GetAwaiter().GetResult() | ConvertFrom-Csv -Delimiter '|'
        $usStocks=[System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($row in $nasdaq) { if ($row.ETF -eq 'N' -and $row.'Test Issue' -eq 'N' -and $row.Symbol) { [void]$usStocks.Add($row.Symbol) } }
        foreach ($row in $other) { if ($row.ETF -eq 'N' -and $row.'Test Issue' -eq 'N' -and $row.'ACT Symbol') { [void]$usStocks.Add($row.'ACT Symbol') } }
        if ($usStocks.Count -lt 1000) { throw 'Incomplete US listing data' }
        $eligible=@{}
        foreach ($s in $exchange.symbols) {
            if ($s.status -ne 'TRADING' -or $s.quoteAsset -ne 'USDT') { continue }
            if ($s.contractType -eq 'PERPETUAL' -and $s.underlyingType -eq 'COIN') { $eligible[$s.symbol]='crypto' }
            elseif ($s.contractType -eq 'TRADIFI_PERPETUAL' -and $s.underlyingType -eq 'EQUITY' -and $usStocks.Contains([string]$s.baseAsset)) { $eligible[$s.symbol]='stock' }
        }
        $crypto=@(); $stock=@()
        foreach ($t in $tickers) {
            if (-not $eligible.ContainsKey([string]$t.symbol)) { continue }
            $item=[PSCustomObject]@{ symbol=[string]$t.symbol; volume=[decimal]::Parse([string]$t.quoteVolume,[System.Globalization.CultureInfo]::InvariantCulture) }
            if ($eligible[$t.symbol] -eq 'crypto') { $crypto += $item } else { $stock += $item }
        }
        $script:cryptoRanking=@($crypto | Sort-Object volume -Descending | Select-Object -First 10)
        $script:stockRanking=@($stock | Sort-Object volume -Descending | Select-Object -First 10)
        if ($script:cryptoRanking.Count -eq 0 -or $script:stockRanking.Count -eq 0) { throw 'Ranking empty' }
        $script:rankingStatus='按币安滚动 24 小时 USDT 成交额排序，约每 5 分钟更新'
        $script:nextRanking=[datetime]::Now.AddMinutes(5)
    } catch {
        $script:rankingStatus='排行更新失败，将自动重试；行情仍会刷新'
    } finally { $script:rankTasks=$null }
}
function Select-Symbol($index,$symbol) {
    $script:selected[$index]=$symbol
    $slot=$script:slots[$index]
    $slot.label.Text=$symbol.Replace('USDT','')+' ...'
    $slot.label.ForeColor=[System.Drawing.Color]::White
    $slot.next=[datetime]::MinValue
    Save-Settings
}
function Open-SymbolMenu($index) {
    $menu=$script:symbolMenu
    if ($menu.Visible) { $menu.Close() }
    while ($menu.Items.Count -gt 0) {
        $oldItem=$menu.Items[0]
        $menu.Items.Remove($oldItem)
        $oldItem.Dispose()
    }
    $heading=$menu.Items.Add(('第 {0} 组：选择行情' -f ($index+1)))
    $heading.Enabled=$false
    foreach ($category in @('crypto','stock')) {
        $title=if ($category -eq 'crypto') { '加密货币成交额前十' } else { '美股合约成交额前十' }
        $ranking=if ($category -eq 'crypto') { $script:cryptoRanking } else { $script:stockRanking }
        $group=[System.Windows.Forms.ToolStripMenuItem]::new($title)
        [void]$menu.Items.Add($group)
        if ($null -eq $ranking -or @($ranking).Count -eq 0) { $empty=$group.DropDownItems.Add($script:rankingStatus); $empty.Enabled=$false }
        else {
            foreach ($entry in $ranking) {
                $item=[System.Windows.Forms.ToolStripMenuItem]::new($entry.symbol)
                $item.Checked=($script:selected[$index] -eq $entry.symbol)
                $item.Tag=[PSCustomObject]@{ index=$index; symbol=$entry.symbol }
                $item.Add_Click({ param($sender,$eventArgs) Select-Symbol $sender.Tag.index $sender.Tag.symbol })
                [void]$group.DropDownItems.Add($item)
            }
        }
    }
    [void]$menu.Items.Add('-')
    $statusItem=$menu.Items.Add($script:rankingStatus); $statusItem.Enabled=$false
    $menu.Show($script:slots[$index].label,[System.Drawing.Point]::new(0,-5))
}
$oneItem.Add_Click({ $script:visibleCount=1; Update-Size; Save-Settings })
$twoItem.Add_Click({ $script:visibleCount=2; Update-Size; Save-Settings; $script:slots[1].next=[datetime]::MinValue })
$refreshItem.Add_Click({ foreach($slot in $script:slots){$slot.next=[datetime]::MinValue}; $script:nextRanking=[datetime]::MinValue })
$resetItem.Add_Click({ $script:manualPosition=$false; Move-ToScreenTop; Save-Settings; Show-WidgetOnTop })
$exitItem.Add_Click({ $form.Close() })
foreach ($slot in $script:slots) {
    $slot.label.Add_MouseDown({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $script:mouseDownPoint=[System.Windows.Forms.Cursor]::Position; $script:dragging=$false } })
    $slot.label.Add_MouseMove({
        if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left -and -not $script:dragging) {
            $p=[System.Windows.Forms.Cursor]::Position
            if ([Math]::Abs($p.X-$script:mouseDownPoint.X) -gt 5 -or [Math]::Abs($p.Y-$script:mouseDownPoint.Y) -gt 5) {
                $script:dragging=$true; $script:manualPosition=$true
                [void][TaskbarNative]::ReleaseCapture(); [void][TaskbarNative]::SendMessage($form.Handle,0xA1,[IntPtr]2,[IntPtr]::Zero)
                Save-Settings
            }
        }
    })
    $slot.label.Add_MouseUp({ param($sender,$eventArgs) if ($eventArgs.Button -eq [System.Windows.Forms.MouseButtons]::Left -and -not $script:dragging) { Open-SymbolMenu ([int]$sender.Tag) } })
}
$timer=[System.Windows.Forms.Timer]::new()
$timer.Interval=500
$timer.Add_Tick({
    if (Test-Path -LiteralPath $showSignalPath) {
        Remove-Item -LiteralPath $showSignalPath -Force -ErrorAction SilentlyContinue
        if (-not (Test-VisiblePosition $form.Location)) { $script:manualPosition=$false; Move-ToScreenTop; Save-Settings }
        Show-WidgetOnTop
    }
    for ($i=0; $i -lt $script:visibleCount; $i++) {
        $slot=$script:slots[$i]
        if ($null -ne $slot.task -and $slot.task.IsCompleted) {
            try {
                $data=$slot.task.GetAwaiter().GetResult() | ConvertFrom-Json
                if ($slot.requested -eq $script:selected[$i]) {
                    $amount=[decimal]::Parse([string]$data.lastPrice,[System.Globalization.CultureInfo]::InvariantCulture)
                    $change=[decimal]::Parse([string]$data.priceChangePercent,[System.Globalization.CultureInfo]::InvariantCulture)
                    $sign=if ($change -gt 0){'+'}else{''}
                    $price=$amount.ToString('#,##0.00########',[System.Globalization.CultureInfo]::InvariantCulture)
                    $slot.label.Text='{0} {1} {2}{3:N2}%' -f $slot.requested.Replace('USDT',''),$price,$sign,$change
                    if ($change -gt 0) {$slot.label.ForeColor=[System.Drawing.Color]::FromArgb(14,203,129)} elseif ($change -lt 0) {$slot.label.ForeColor=[System.Drawing.Color]::FromArgb(246,70,93)} else {$slot.label.ForeColor=[System.Drawing.Color]::White}
                    $slot.lastGood=[datetime]::Now
                    $tip.SetToolTip($slot.label,('币安 {0} USDT 永续合约：最新成交价和滚动 24 小时涨跌幅，约 2 秒刷新，更新于 {1:HH:mm:ss}。左键选择品种，右键设置。' -f $slot.requested.Replace('USDT',''),$slot.lastGood))
                }
            } catch {
                if ($slot.requested -eq $script:selected[$i]) { $slot.label.ForeColor=[System.Drawing.Color]::Orange; if ($null -eq $slot.lastGood -or $slot.label.Text -like '*...') { $slot.label.Text=$script:selected[$i].Replace('USDT','')+' 离线' }; $tip.SetToolTip($slot.label,'行情更新失败，橙色表示当前价格可能已过期。') }
            }
            $slot.task=$null
        }
        if ($null -eq $slot.task -and [datetime]::Now -ge $slot.next) { Start-PriceRequest $i }
    }
    if ($null -ne $script:rankTasks) { Finish-RankRequests }
    if ($null -eq $script:rankTasks -and [datetime]::Now -ge $script:nextRanking) { Start-RankRequests }
    if (-not $script:manualPosition) { Move-ToScreenTop }
    if ([datetime]::Now -ge $script:nextRaise -and -not $script:symbolMenu.Visible -and -not $context.Visible) { Show-WidgetOnTop; $script:nextRaise=[datetime]::Now.AddSeconds(3) }
})
Update-Size
if ($null -ne $script:savedPosition -and (Test-VisiblePosition $script:savedPosition)) { $form.Location=$script:savedPosition; $script:manualPosition=$true }
$form.Add_Shown({ if (-not $script:manualPosition) { Move-ToScreenTop }; Show-WidgetOnTop; $timer.Start(); Start-RankRequests })
$form.Add_FormClosed({ $timer.Stop(); $timer.Dispose(); $client.Dispose(); $tip.Dispose(); $instanceMutex.ReleaseMutex(); $instanceMutex.Dispose() })
[System.Windows.Forms.Application]::Run($form)
