Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
$script:appVersion = '1.3.1'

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
$script:watchlist = @()
$script:visibleCount = 2
$script:savedPosition = $null
try {
    if (Test-Path -LiteralPath $settingsPath) {
        $saved = Get-Content -LiteralPath $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (@($saved.symbols).Count -ge 2 -and $saved.symbols[0] -match '^[A-Z0-9]+USDT$' -and $saved.symbols[1] -match '^[A-Z0-9]+USDT$') { $script:selected = @($saved.symbols[0], $saved.symbols[1]) }
        if ($null -ne $saved.watchlist) { $script:watchlist = @($saved.watchlist | Where-Object { $_ -match '^[A-Z0-9]+USDT$' } | Select-Object -Unique -First 5) }
        if ([int]$saved.visibleCount -in @(1,2)) { $script:visibleCount = [int]$saved.visibleCount }
        if ($null -ne $saved.x -and $null -ne $saved.y) { $script:savedPosition = [System.Drawing.Point]::new([int]$saved.x,[int]$saved.y) }
    } elseif (Test-Path -LiteralPath $legacyPath) {
        $old = (Get-Content -LiteralPath $legacyPath -Raw).Trim()
        if ($old -in @('ETH','BTC')) { $script:selected[0] = $old + 'USDT'; $script:selected[1] = if ($old -eq 'ETH') { 'BTCUSDT' } else { 'ETHUSDT' } }
    }
} catch { }
if ($script:watchlist.Count -eq 0) { $script:watchlist = @($script:selected | Select-Object -Unique -First 5) }
$script:manualPosition = $false
$script:mouseDownPoint = [System.Drawing.Point]::Empty
$script:dragging = $false
$script:nextRaise = [datetime]::MinValue
$script:nextRanking = [datetime]::MinValue
$script:rankTasks = $null
$script:cryptoRanking = @()
$script:stockRanking = @()
$script:rankingStatus = '排行正在加载'
$script:eligibleSymbols = @{}
$script:rotateIndex = 0
$script:nextRotate = [datetime]::Now.AddSeconds(6)
$script:displayCount = 2
$script:activeNews = $null
$script:newsQueue = [System.Collections.Generic.Queue[object]]::new()
$script:seenNews = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$script:seenNewsOrder = [System.Collections.Generic.Queue[string]]::new()
$script:newsInitialized = $false
$script:newsTask = $null
$script:nextNews = [datetime]::MinValue
$script:newsStatus = '金十快讯：正在连接'
$script:newsOffset = 0
$script:nextClock = [datetime]::MinValue
$script:priceWidth = 154
$script:clockWidth = 140
$script:cardGap = 3
$script:priceFonts = @(
    [System.Drawing.Font]::new('Segoe UI',9,[System.Drawing.FontStyle]::Bold),
    [System.Drawing.Font]::new('Segoe UI',8,[System.Drawing.FontStyle]::Bold),
    [System.Drawing.Font]::new('Segoe UI',7,[System.Drawing.FontStyle]::Bold),
    [System.Drawing.Font]::new('Segoe UI',6,[System.Drawing.FontStyle]::Bold)
)
$script:clockFonts = @(
    [System.Drawing.Font]::new('Microsoft YaHei UI',9,[System.Drawing.FontStyle]::Bold),
    [System.Drawing.Font]::new('Microsoft YaHei UI',8,[System.Drawing.FontStyle]::Bold),
    [System.Drawing.Font]::new('Microsoft YaHei UI',7,[System.Drawing.FontStyle]::Bold)
)
$client = [System.Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(15)
$client.DefaultRequestHeaders.UserAgent.ParseAdd('WindowsCryptoPriceWidget/2.0')
$newsClient = [System.Net.Http.HttpClient]::new()
$newsClient.Timeout = [TimeSpan]::FromSeconds(12)
$newsClient.DefaultRequestHeaders.Add('x-app-id','bVBF4FyRTn5NJF5n')
$newsClient.DefaultRequestHeaders.Add('x-version','1.0.0')
$newsClient.DefaultRequestHeaders.Referrer = [uri]'https://www.jin10.com/'

$form = [System.Windows.Forms.Form]::new()
$form.Text = 'Binance Futures Price'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.ShowInTaskbar = $false
$form.TopMost = $true
$form.BackColor = [System.Drawing.Color]::FromArgb(25,26,29)
$form.Size = [System.Drawing.Size]::new(454,38)
$tip = [System.Windows.Forms.ToolTip]::new()
$script:slots = @()
for ($i = 0; $i -lt 2; $i++) {
    $label = [System.Windows.Forms.Label]::new()
    $label.Location = [System.Drawing.Point]::new(($i * $script:priceWidth),0)
    $label.Size = [System.Drawing.Size]::new($script:priceWidth,38)
    $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $label.ForeColor = [System.Drawing.Color]::White
    $label.Font = $script:priceFonts[0]
    $label.AutoEllipsis = $true
    $label.Cursor = [System.Windows.Forms.Cursors]::Hand
    $label.Tag = $i
    $label.Text = $script:selected[$i].Replace('USDT','') + ' ...'
    $form.Controls.Add($label)
    $script:slots += [PSCustomObject]@{ label=$label; task=$null; cancel=$null; requested=''; next=[datetime]::MinValue; lastGood=$null }
}
$newsLabel = [System.Windows.Forms.Label]::new()
$newsLabel.Location = [System.Drawing.Point]::new(0,0)
$newsLabel.Size = [System.Drawing.Size]::new((2*$script:priceWidth),38)
$newsLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$newsLabel.ForeColor = [System.Drawing.Color]::FromArgb(255,210,90)
$newsLabel.Font = [System.Drawing.Font]::new('Microsoft YaHei UI',9,[System.Drawing.FontStyle]::Bold)
$newsLabel.Cursor = [System.Windows.Forms.Cursors]::Hand
$newsLabel.Visible = $false
$form.Controls.Add($newsLabel)
$clockLabel = [System.Windows.Forms.Label]::new()
$clockLabel.Size = [System.Drawing.Size]::new($script:clockWidth,38)
$clockLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$clockLabel.ForeColor = [System.Drawing.Color]::LightGray
$clockLabel.Font = $script:clockFonts[0]
$clockLabel.AutoEllipsis = $true
$clockLabel.Text = '美股时间计算中'
$form.Controls.Add($clockLabel)
$tip.SetToolTip($clockLabel,'美股常规交易时段倒计时（纽约时间）；临时休市请以交易所公告为准。')

$context = [System.Windows.Forms.ContextMenuStrip]::new()
$script:symbolMenu = [System.Windows.Forms.ContextMenuStrip]::new()
$oneItem = $context.Items.Add('只显示一组')
$twoItem = $context.Items.Add('显示两组')
$refreshItem = $context.Items.Add('刷新行情与排行')
$resetItem = $context.Items.Add('回到屏幕顶部居中')
[void]$context.Items.Add('-')
$newsStatusItem = $context.Items.Add($script:newsStatus)
$newsStatusItem.Enabled = $false
[void]$context.Items.Add('-')
$versionItem = $context.Items.Add(('版本 v{0}' -f $script:appVersion))
$versionItem.Enabled = $false
$exitItem = $context.Items.Add('退出')
foreach ($slot in $script:slots) { $slot.label.ContextMenuStrip = $context }
$newsLabel.ContextMenuStrip = $context
$clockLabel.ContextMenuStrip = $context
$form.ContextMenuStrip = $context

function Save-Settings {
    $x=$null; $y=$null
    if ($script:manualPosition) { $x=$form.Location.X; $y=$form.Location.Y }
    @{ symbols=@($script:selected); watchlist=@($script:watchlist); visibleCount=$script:visibleCount; x=$x; y=$y } | ConvertTo-Json -Compress | Set-Content -LiteralPath $settingsPath -Encoding UTF8
}
function Update-Size {
    $script:displayCount=[Math]::Min($script:visibleCount,$script:watchlist.Count)
    $gap=if ($script:watchlist.Count -le 2) { $script:cardGap } else { 0 }
    $back=if ($gap -gt 0) { [System.Drawing.Color]::FromArgb(39,40,44) } else { $form.BackColor }
    $priceWidth=$script:priceWidth*$script:displayCount+$gap*($script:displayCount-1)
    for ($n=0; $n -lt 2; $n++) {
        $script:slots[$n].label.Location=[System.Drawing.Point]::new(($n*($script:priceWidth+$gap)),0)
        $script:slots[$n].label.BackColor=$back
        $script:slots[$n].label.Visible = ($n -lt $script:displayCount -and $null -eq $script:activeNews)
    }
    $newsLabel.Size=[System.Drawing.Size]::new($priceWidth,38)
    $newsLabel.BackColor=$back
    $newsLabel.Visible=($null -ne $script:activeNews)
    if ($newsLabel.Visible) { $newsLabel.BringToFront() }
    $clockLabel.Location=[System.Drawing.Point]::new(($priceWidth+$gap),0)
    $clockLabel.BackColor=$back
    $form.Size = [System.Drawing.Size]::new(($priceWidth+$gap+$script:clockWidth),38)
    $oneItem.Checked = ($script:visibleCount -eq 1)
    $twoItem.Checked = ($script:visibleCount -eq 2)
}
function Set-FittingText($label,[string]$text,$fonts) {
    foreach ($font in $fonts) {
        if ([System.Windows.Forms.TextRenderer]::MeasureText($text,$font).Width -le ($label.Width-4)) {
            $label.Font=$font; $label.Text=$text; return $true
        }
    }
    return $false
}
function Set-QuoteText($label,[string]$symbol,[string]$price,[string]$percent) {
    $single='{0} {1} {2}' -f $symbol,$price,$percent
    $singleLineFonts=@($script:priceFonts | Select-Object -First 3)
    if (Set-FittingText $label $single $singleLineFonts) { return }
    $twoLines='{0}`n{1} {2}' -f $symbol,$price,$percent
    $twoLines=$twoLines.Replace('`n',"`n")
    foreach ($font in $script:priceFonts) {
        $first=[System.Windows.Forms.TextRenderer]::MeasureText($symbol,$font).Width
        $second=[System.Windows.Forms.TextRenderer]::MeasureText(($price+' '+$percent),$font).Width
        if ([Math]::Max($first,$second) -le ($label.Width-4)) { $label.Font=$font; $label.Text=$twoLines; return }
    }
    $label.Font=$script:priceFonts[-1]; $label.Text=$twoLines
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
# BEGIN MARKET CALENDAR
function Get-NthWeekday([int]$year,[int]$month,[int]$dayOfWeek,[int]$nth) {
    $first=[datetime]::new($year,$month,1)
    return $first.AddDays((($dayOfWeek-[int]$first.DayOfWeek+7)%7)+7*($nth-1))
}
function Get-EasterSunday([int]$year) {
    $a=$year%19; $b=[int][math]::Floor($year/100); $c=$year%100
    $d=[int][math]::Floor($b/4); $e=$b%4; $f=[int][math]::Floor(($b+8)/25)
    $g=[int][math]::Floor(($b-$f+1)/3); $h=(19*$a+$b-$d-$g+15)%30
    $i=[int][math]::Floor($c/4); $k=$c%4; $l=(32+2*$e+2*$i-$h-$k)%7
    $m=[int][math]::Floor(($a+11*$h+22*$l)/451); $n=$h+$l-7*$m+114
    return [datetime]::new($year,[int][math]::Floor($n/31),($n%31)+1)
}
function Get-ObservedHoliday([datetime]$date) {
    if ($date.DayOfWeek -eq [DayOfWeek]::Saturday) { return $date.AddDays(-1) }
    if ($date.DayOfWeek -eq [DayOfWeek]::Sunday) { return $date.AddDays(1) }
    return $date
}
function Get-UsMarketCalendar([int]$year) {
    $holidays=[System.Collections.Generic.HashSet[datetime]]::new()
    $newYear=[datetime]::new($year,1,1)
    if ($newYear.DayOfWeek -ne [DayOfWeek]::Saturday) { [void]$holidays.Add((Get-ObservedHoliday $newYear)) }
    [void]$holidays.Add((Get-NthWeekday $year 1 1 3))
    [void]$holidays.Add((Get-NthWeekday $year 2 1 3))
    [void]$holidays.Add((Get-EasterSunday $year).AddDays(-2))
    $may31=[datetime]::new($year,5,31)
    [void]$holidays.Add($may31.AddDays(-((([int]$may31.DayOfWeek-1)+7)%7)))
    if ($year -ge 2022) { [void]$holidays.Add((Get-ObservedHoliday ([datetime]::new($year,6,19)))) }
    [void]$holidays.Add((Get-ObservedHoliday ([datetime]::new($year,7,4))))
    [void]$holidays.Add((Get-NthWeekday $year 9 1 1))
    $thanksgiving=Get-NthWeekday $year 11 4 4
    [void]$holidays.Add($thanksgiving)
    [void]$holidays.Add((Get-ObservedHoliday ([datetime]::new($year,12,25))))
    $early=[System.Collections.Generic.HashSet[datetime]]::new()
    [void]$early.Add($thanksgiving.AddDays(1))
    foreach ($date in @([datetime]::new($year,7,3),[datetime]::new($year,12,24))) {
        if ($date.DayOfWeek -notin @([DayOfWeek]::Saturday,[DayOfWeek]::Sunday) -and -not $holidays.Contains($date)) { [void]$early.Add($date) }
    }
    return @{ holidays=$holidays; early=$early }
}
function Get-UsMarketClock([datetimeoffset]$nowUtc) {
    $tz=[System.TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
    $nowEastern=[System.TimeZoneInfo]::ConvertTime($nowUtc,$tz).DateTime
    $date=$nowEastern.Date
    for ($day=0; $day -lt 12; $day++) {
        $candidate=$date.AddDays($day)
        $cal=Get-UsMarketCalendar $candidate.Year
        if ($candidate.DayOfWeek -in @([DayOfWeek]::Saturday,[DayOfWeek]::Sunday) -or $cal.holidays.Contains($candidate)) { continue }
        $open=$candidate.AddHours(9).AddMinutes(30)
        $close=$candidate.AddHours($(if ($cal.early.Contains($candidate)) {13} else {16}))
        if ($nowEastern -lt $open) { $target=$open; $status='开盘'; break }
        if ($nowEastern -ge $open -and $nowEastern -lt $close) { $target=$close; $status='收盘'; break }
    }
    if ($null -eq $target) { throw 'Unable to determine next NYSE session' }
    $targetUtc=[System.TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($target,[DateTimeKind]::Unspecified),$tz)
    $seconds=[Math]::Max(0,[Math]::Ceiling(($targetUtc-$nowUtc.UtcDateTime).TotalSeconds))
    return @{ status=$status; seconds=[long]$seconds; target=$target; eastern=$nowEastern; early=$cal.early.Contains($candidate) }
}
function Update-MarketClock {
    try {
        $clock=Get-UsMarketClock ([datetimeoffset]::UtcNow)
        $span=[timespan]::FromSeconds($clock.seconds)
        if ($span.Days -gt 0) { $remaining='{0}天{1:00}:{2:00}:{3:00}' -f $span.Days,$span.Hours,$span.Minutes,$span.Seconds }
        else { $remaining='{0:00}:{1:00}:{2:00}' -f $span.Hours,$span.Minutes,$span.Seconds }
        $clockText='美股'+$clock.status+' '+$remaining
        if (-not (Set-FittingText $clockLabel $clockText $script:clockFonts)) { $clockLabel.Font=$script:clockFonts[-1]; $clockLabel.Text=$clockText }
        $clockLabel.ForeColor=[System.Drawing.Color]::LightGray
        $note=if ($clock.early -and $clock.status -eq '收盘') { '（提前收盘）' } else { '' }
        $tip.SetToolTip($clockLabel,('纽交所常规时段{0}{1}，纽约时间 {2:yyyy-MM-dd HH:mm}。临时停市请以交易所公告为准。' -f $clock.status,$note,$clock.target))
    } catch {
        $clockLabel.Text='美股时间不可用'
        $clockLabel.ForeColor=[System.Drawing.Color]::Orange
        $tip.SetToolTip($clockLabel,'无法计算纽约交易时间，请检查系统时区数据。')
    }
}
# END MARKET CALENDAR

function Start-PriceRequest($index) {
    $slot=$script:slots[$index]
    if ($null -ne $slot.task) { return }
    $slot.requested=$script:selected[$index]
    $slot.cancel=[System.Threading.CancellationTokenSource]::new()
    $slot.task=$client.GetAsync(('https://fapi.binance.com/fapi/v1/ticker/24hr?symbol={0}' -f $slot.requested),$slot.cancel.Token)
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
        $usStocks=[System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $stockDataOk=$false
        try {
            $nasdaq=$tasks.nasdaq.GetAwaiter().GetResult() | ConvertFrom-Csv -Delimiter '|'
            $other=$tasks.other.GetAwaiter().GetResult() | ConvertFrom-Csv -Delimiter '|'
            foreach ($row in $nasdaq) { if ($row.ETF -eq 'N' -and $row.'Test Issue' -eq 'N' -and $row.Symbol) { [void]$usStocks.Add($row.Symbol) } }
            foreach ($row in $other) { if ($row.ETF -eq 'N' -and $row.'Test Issue' -eq 'N' -and $row.'ACT Symbol') { [void]$usStocks.Add($row.'ACT Symbol') } }
            $stockDataOk=($usStocks.Count -ge 1000)
        } catch { $stockDataOk=$false }
        $eligible=@{}
        foreach ($s in $exchange.symbols) {
            if ($s.status -ne 'TRADING' -or $s.quoteAsset -ne 'USDT') { continue }
            if ($s.contractType -eq 'PERPETUAL' -and $s.underlyingType -eq 'COIN') { $eligible[$s.symbol]='crypto' }
            elseif ($stockDataOk -and $s.contractType -eq 'TRADIFI_PERPETUAL' -and $s.underlyingType -eq 'EQUITY' -and $usStocks.Contains([string]$s.baseAsset)) { $eligible[$s.symbol]='stock' }
        }
        $script:eligibleSymbols=$eligible
        $crypto=@(); $stock=@()
        foreach ($t in $tickers) {
            if (-not $eligible.ContainsKey([string]$t.symbol)) { continue }
            $item=[PSCustomObject]@{ symbol=[string]$t.symbol; volume=[decimal]::Parse([string]$t.quoteVolume,[System.Globalization.CultureInfo]::InvariantCulture) }
            if ($eligible[$t.symbol] -eq 'crypto') { $crypto += $item } else { $stock += $item }
        }
        $script:cryptoRanking=@($crypto | Sort-Object volume -Descending | Select-Object -First 10)
        if ($script:cryptoRanking.Count -eq 0) { throw 'Crypto ranking empty' }
        if ($stockDataOk) {
            $script:stockRanking=@($stock | Sort-Object volume -Descending | Select-Object -First 10)
            $script:rankingStatus='按币安滚动 24 小时 USDT 成交额排序，约每 5 分钟更新'
            $script:nextRanking=[datetime]::Now.AddMinutes(5)
        } else {
            $script:rankingStatus='美股名单暂不可用；加密货币排行正常，将自动重试'
            $script:nextRanking=[datetime]::Now.AddSeconds(30)
        }
    } catch {
        $script:rankingStatus='排行更新失败，将自动重试；行情仍会刷新'
    } finally { $script:rankTasks=$null }
}
function Sync-WatchSymbols {
    if ($script:watchlist.Count -eq 0) { return }
    if ($script:watchlist.Count -le 2) { $script:rotateIndex=0 }
    $script:rotateIndex=$script:rotateIndex % $script:watchlist.Count
    $next=@($script:watchlist[$script:rotateIndex],$script:watchlist[(($script:rotateIndex+1)%$script:watchlist.Count)])
    for ($n=0; $n -lt 2; $n++) {
        if ($script:selected[$n] -ne $next[$n]) {
            $slot=$script:slots[$n]
            if ($null -ne $slot.cancel) { $slot.cancel.Cancel(); $slot.cancel.Dispose(); $slot.cancel=$null; $slot.task=$null }
            $slot.label.Text=$next[$n].Substring(0,$next[$n].Length-4)+' ...'
            $slot.label.Font=$script:priceFonts[0]
            $slot.label.ForeColor=[System.Drawing.Color]::White
            $slot.lastGood=$null
            $slot.next=[datetime]::MinValue
        }
    }
    $script:selected=$next
    Update-Size
}
function Toggle-Watch($symbol) {
    if ($script:watchlist -contains $symbol) {
        if ($script:watchlist.Count -le 1) { [void][System.Windows.Forms.MessageBox]::Show('至少保留一个关注品种。','关注列表'); return }
        $script:watchlist=@($script:watchlist | Where-Object { $_ -ne $symbol })
    } else {
        if ($script:watchlist.Count -ge 5) { [void][System.Windows.Forms.MessageBox]::Show('最多关注五个品种，请先取消一个。','关注列表'); return }
        $script:watchlist=@($script:watchlist)+@($symbol)
    }
    $script:rotateIndex=0
    if ($null -ne $script:activeNews -and $script:watchlist -notcontains $script:activeNews.symbol) { $script:activeNews=$null; Show-NextNews }
    Sync-WatchSymbols
    $script:nextRotate=[datetime]::Now.AddSeconds(6)
    Save-Settings
}
function Add-CustomWatch {
    Add-Type -AssemblyName Microsoft.VisualBasic
    $inputValue=[Microsoft.VisualBasic.Interaction]::InputBox('输入币安 USDT 永续合约代码，例如 SOL 或 SOLUSDT：','添加关注品种','')
    if ([string]::IsNullOrWhiteSpace($inputValue)) { return }
    $symbol=$inputValue.Trim().ToUpperInvariant()
    if (-not $symbol.EndsWith('USDT')) { $symbol+='USDT' }
    if (-not $script:eligibleSymbols.ContainsKey($symbol)) { [void][System.Windows.Forms.MessageBox]::Show('未找到可交易的币安 USDT 永续合约，或品种列表尚未加载完成。','添加关注品种'); return }
    if ($script:watchlist -contains $symbol) { [void][System.Windows.Forms.MessageBox]::Show('该品种已经在关注列表中。','添加关注品种'); return }
    Toggle-Watch $symbol
}
function Open-SymbolMenu($index) {
    $menu=$script:symbolMenu
    if ($menu.Visible) { $menu.Close() }
    while ($menu.Items.Count -gt 0) {
        $oldItem=$menu.Items[0]
        $menu.Items.Remove($oldItem)
        $oldItem.Dispose()
    }
    $heading=$menu.Items.Add(('关注品种：{0}/5，点击添加或取消' -f $script:watchlist.Count))
    $heading.Enabled=$false
    foreach ($category in @('watched','crypto','stock')) {
        $title=switch ($category) { 'watched' {'当前关注'} 'crypto' {'加密货币成交额前十'} 'stock' {'美股合约成交额前十'} }
        $ranking=switch ($category) { 'watched' { @($script:watchlist | ForEach-Object { [PSCustomObject]@{symbol=$_} }) } 'crypto' { $script:cryptoRanking } 'stock' { $script:stockRanking } }
        $group=[System.Windows.Forms.ToolStripMenuItem]::new($title)
        [void]$menu.Items.Add($group)
        if ($null -eq $ranking -or @($ranking).Count -eq 0) { $empty=$group.DropDownItems.Add($script:rankingStatus); $empty.Enabled=$false }
        else {
            foreach ($entry in $ranking) {
                $item=[System.Windows.Forms.ToolStripMenuItem]::new($entry.symbol)
                $item.Checked=($script:watchlist -contains $entry.symbol)
                $item.Tag=$entry.symbol
                $item.Add_Click({ param($sender,$eventArgs) Toggle-Watch ([string]$sender.Tag) })
                [void]$group.DropDownItems.Add($item)
            }
        }
    }
    [void]$menu.Items.Add('-')
    $custom=$menu.Items.Add('添加其他币安合约...')
    $custom.Add_Click({ Add-CustomWatch })
    $statusItem=$menu.Items.Add($script:rankingStatus); $statusItem.Enabled=$false
    $menu.Show($script:slots[$index].label,[System.Drawing.Point]::new(0,-5))
}
# BEGIN JIN10 NEWS
$script:newsAliases = @{
    BTC=@('比特币','Bitcoin'); ETH=@('以太坊','以太币','Ethereum'); SOL=@('Solana','索拉纳')
    XRP=@('瑞波币','瑞波','Ripple'); DOGE=@('狗狗币','Dogecoin'); BNB=@('币安币','Binance Coin')
    ADA=@('艾达币','Cardano'); AVAX=@('Avalanche'); LINK=@('Chainlink'); LTC=@('莱特币','Litecoin')
    GOOGL=@('谷歌','Google','Alphabet'); GOOG=@('谷歌','Google','Alphabet'); NVDA=@('英伟达','Nvidia')
    TSLA=@('特斯拉','Tesla'); AAPL=@('苹果公司','Apple'); MSFT=@('微软','Microsoft')
    AMZN=@('亚马逊','Amazon'); META=@('Meta Platforms','脸书'); MSTR=@('Strategy Inc','MicroStrategy','微策略')
    COIN=@('Coinbase'); SNDK=@('闪迪','Sandisk'); MU=@('美光','Micron'); INTC=@('英特尔','Intel')
}
function Get-NewsMatch([string]$text) {
    foreach ($symbol in $script:watchlist) {
        $base=$symbol.Substring(0,$symbol.Length-4)
        $pattern='(?<![A-Za-z0-9])'+[regex]::Escape($base)+'(?![A-Za-z0-9])'
        if ([regex]::IsMatch($text,$pattern,[System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return $symbol }
        if ($script:newsAliases.ContainsKey($base)) {
            foreach ($alias in $script:newsAliases[$base]) {
                if ($alias -match '^[A-Za-z0-9 .]+$') {
                    $pattern='(?<![A-Za-z0-9])'+[regex]::Escape($alias)+'(?![A-Za-z0-9])'
                    if ([regex]::IsMatch($text,$pattern,[System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return $symbol }
                } elseif ($text.Contains($alias)) { return $symbol }
            }
        }
    }
    return $null
}
function Remember-NewsId([string]$id) {
    if ($script:seenNews.Add($id)) {
        $script:seenNewsOrder.Enqueue($id)
        if ($script:seenNewsOrder.Count -gt 2000) { [void]$script:seenNews.Remove($script:seenNewsOrder.Dequeue()) }
    }
}
function Show-NextNews {
    if ($null -ne $script:activeNews) { return }
    while ($script:newsQueue.Count -gt 0 -and $null -eq $script:activeNews) {
        $candidate=$script:newsQueue.Dequeue()
        if ($script:watchlist -contains $candidate.symbol) { $script:activeNews=$candidate }
    }
    if ($null -eq $script:activeNews) { return }
    $script:newsOffset=0
    $tip.SetToolTip($newsLabel,('金十快讯：'+$script:activeNews.text+'。点击查看金十原文。'))
    Update-Size
}
function Process-Jin10Items($items) {
    $list=@($items)
    [array]::Reverse($list)
    foreach ($item in $list) {
        $id=[string]$item.id
        if ($id -notmatch '^\d{14,24}$' -or $script:seenNews.Contains($id)) { continue }
        Remember-NewsId $id
        if (-not $script:newsInitialized) { continue }
        if ([int]$item.type -eq 1) { continue }
        $raw=[string]$item.data.content
        if ([string]::IsNullOrWhiteSpace($raw)) { $raw=[string]$item.data.title }
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        $plain=[System.Net.WebUtility]::HtmlDecode(([regex]::Replace($raw,'<[^>]*>',' ')))
        $plain=([regex]::Replace($plain,'\s+',' ')).Trim()
        $matched=Get-NewsMatch $plain
        if ($matched -and $script:newsQueue.Count -lt 20) {
            $script:newsQueue.Enqueue([PSCustomObject]@{id=$id;symbol=$matched;text=$plain;url=('https://flash.jin10.com/detail/'+$id)})
        }
    }
    $script:newsInitialized=$true
    Show-NextNews
}
function Update-NewsMarquee {
    if ($null -eq $script:activeNews) { return }
    $text=('【金十 '+$script:activeNews.symbol+'】'+$script:activeNews.text+'　点击查看原文　　')
    if ($text.Length -eq 0) { return }
    $count=[Math]::Min(40,$text.Length)
    $joined=$text+$text
    $start=$script:newsOffset % $text.Length
    if ([char]::IsLowSurrogate($text[$start])) { $start=($start+1)%$text.Length }
    while ($count -gt 1 -and [System.Windows.Forms.TextRenderer]::MeasureText($joined.Substring($start,$count),$newsLabel.Font).Width -gt ($newsLabel.Width-8)) { $count-- }
    if ($count -gt 1 -and [char]::IsHighSurrogate($joined[$start+$count-1])) { $count-- }
    $newsLabel.Text=$joined.Substring($start,$count)
    $script:newsOffset=($start+1)%$text.Length
}
function Start-Jin10Request {
    if ($null -ne $script:newsTask) { return }
    $script:newsTask=$newsClient.GetStringAsync('https://flash-api.jin10.com/get_flash_list?channel=-8200&vip=1')
    $script:nextNews=[datetime]::Now.AddSeconds(15)
}
function Finish-Jin10Request {
    if ($null -eq $script:newsTask -or -not $script:newsTask.IsCompleted) { return }
    try {
        $data=$script:newsTask.GetAwaiter().GetResult() | ConvertFrom-Json
        if ([int]$data.status -ne 200 -or $null -eq $data.data) { throw '金十快讯返回数据不可用' }
        Process-Jin10Items @($data.data)
        $script:newsStatus='金十快讯：监控中'
    } catch {
        $script:newsStatus='金十快讯：连接失败，将自动重试'
        $script:nextNews=[datetime]::Now.AddSeconds(30)
    } finally { $script:newsTask=$null; $newsStatusItem.Text=$script:newsStatus }
}
$newsLabel.Add_Click({
    if ($null -eq $script:activeNews) { return }
    try {
        $url=[uri]$script:activeNews.url
        if ($url.Scheme -ne 'https' -or $url.Host -ne 'flash.jin10.com' -or $url.AbsolutePath -notmatch '^/detail/\d{14,24}$') { throw 'Invalid news URL' }
        Start-Process -FilePath $url.AbsoluteUri
        $script:activeNews=$null
        if ($script:newsQueue.Count -gt 0) { Show-NextNews } else { Update-Size; $script:nextRotate=[datetime]::Now.AddSeconds(6) }
    } catch { [void][System.Windows.Forms.MessageBox]::Show('无法打开金十原文，请检查浏览器设置。','金十快讯') }
})
# END JIN10 NEWS

$oneItem.Add_Click({ $script:visibleCount=1; Update-Size; Save-Settings })
$twoItem.Add_Click({ $script:visibleCount=2; Update-Size; Save-Settings; $script:slots[1].next=[datetime]::MinValue })
$refreshItem.Add_Click({ foreach($slot in $script:slots){$slot.next=[datetime]::MinValue}; $script:nextRanking=[datetime]::MinValue; $script:nextNews=[datetime]::MinValue })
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
    if ($script:watchlist.Count -gt 2 -and $null -eq $script:activeNews -and [datetime]::Now -ge $script:nextRotate) {
        $readyToRotate=$true
        for ($n=0; $n -lt $script:displayCount; $n++) {
            if ($null -eq $script:slots[$n].lastGood -and $script:slots[$n].label.Text -like '*...') { $readyToRotate=$false }
        }
        if ($readyToRotate) {
            $script:rotateIndex=($script:rotateIndex+1)%$script:watchlist.Count
            Sync-WatchSymbols
            $script:nextRotate=[datetime]::Now.AddSeconds(6)
        }
    }
    for ($i=0; $i -lt $script:displayCount; $i++) {
        $slot=$script:slots[$i]
        if ($null -ne $slot.task -and $slot.task.IsCompleted) {
            try {
                $response=$slot.task.GetAwaiter().GetResult()
                try {
                    [void]$response.EnsureSuccessStatusCode()
                    $json=$response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                } finally { $response.Dispose() }
                $data=$json | ConvertFrom-Json
                if ($slot.requested -eq $script:selected[$i]) {
                    $amount=[decimal]::Parse([string]$data.lastPrice,[System.Globalization.CultureInfo]::InvariantCulture)
                    $change=[decimal]::Parse([string]$data.priceChangePercent,[System.Globalization.CultureInfo]::InvariantCulture)
                    $sign=if ($change -gt 0){'+'}else{''}
                    $price=$amount.ToString('#,##0.00########',[System.Globalization.CultureInfo]::InvariantCulture)
                    $percent='{0}{1:N2}%' -f $sign,$change
                    $base=$slot.requested.Substring(0,$slot.requested.Length-4)
                    Set-QuoteText $slot.label $base $price $percent
                    if ($change -gt 0) {$slot.label.ForeColor=[System.Drawing.Color]::FromArgb(14,203,129)} elseif ($change -lt 0) {$slot.label.ForeColor=[System.Drawing.Color]::FromArgb(246,70,93)} else {$slot.label.ForeColor=[System.Drawing.Color]::White}
                    $slot.lastGood=[datetime]::Now
                    $tip.SetToolTip($slot.label,('币安 {0}USDT 永续：{1} USDT，24 小时 {2}。约 2 秒刷新，更新于 {3:HH:mm:ss}。左键选择品种，右键设置。' -f $base,$price,$percent,$slot.lastGood))
                }
            } catch {
                if ($slot.requested -eq $script:selected[$i]) {
                    $slot.label.ForeColor=[System.Drawing.Color]::Orange
                    if ($null -eq $slot.lastGood -or $slot.label.Text -like '*...') { $slot.label.Text=$script:selected[$i].Replace('USDT','')+' 离线' }
                    $last=if ($null -ne $slot.lastGood) { $slot.lastGood.ToString('HH:mm:ss') } else { '尚无成功报价' }
                    $reason=$_.Exception.GetBaseException().Message
                    if ($reason.Length -gt 140) { $reason=$reason.Substring(0,140) }
                    $tip.SetToolTip($slot.label,('行情更新失败，橙色表示价格可能过期。上次更新：{0}。原因：{1}' -f $last,$reason))
                }
            }
            if ($null -ne $slot.cancel) { $slot.cancel.Dispose(); $slot.cancel=$null }
            $slot.task=$null
        }
        if ($null -eq $slot.task -and [datetime]::Now -ge $slot.next) { Start-PriceRequest $i }
    }
    if ($null -ne $script:rankTasks) { Finish-RankRequests }
    if ($null -eq $script:rankTasks -and [datetime]::Now -ge $script:nextRanking) { Start-RankRequests }
    if ($null -ne $script:newsTask) { Finish-Jin10Request }
    if ($null -eq $script:newsTask -and [datetime]::Now -ge $script:nextNews) { Start-Jin10Request }
    Update-NewsMarquee
    if ([datetime]::Now -ge $script:nextClock) { Update-MarketClock; $script:nextClock=[datetime]::Now.AddSeconds(1) }
    if (-not $script:manualPosition) { Move-ToScreenTop }
    if ([datetime]::Now -ge $script:nextRaise -and -not $script:symbolMenu.Visible -and -not $context.Visible) { Show-WidgetOnTop; $script:nextRaise=[datetime]::Now.AddSeconds(3) }
})
Sync-WatchSymbols
if ($null -ne $script:savedPosition -and (Test-VisiblePosition $script:savedPosition)) { $form.Location=$script:savedPosition; $script:manualPosition=$true }
$form.Add_Shown({ if (-not $script:manualPosition) { Move-ToScreenTop }; Show-WidgetOnTop; $timer.Start(); Start-RankRequests })
$form.Add_FormClosed({ $timer.Stop(); $timer.Dispose(); $client.Dispose(); $newsClient.Dispose(); $tip.Dispose(); $instanceMutex.ReleaseMutex(); $instanceMutex.Dispose() })
[System.Windows.Forms.Application]::Run($form)
