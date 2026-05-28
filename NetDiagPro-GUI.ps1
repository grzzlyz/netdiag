#Requires -Version 5.1
<#
=====================================================================
 NetDiagPro-GUI.ps1   v5.0   Network Diagnostics  (Windows GUI)
=====================================================================
 A clickable window: Sweep / Monitor (Deco) / Monitor (Modem) / Stop,
 a real progress bar (accurate countdown for Sweep; animated for the
 open-ended monitors) with a live ETA, live stats, and a scrolling log.

 All network work runs on a BACKGROUND thread so the window never
 freezes. Results are written to Desktop\NetDiag\ exactly like the
 console version (CSV, outages.log, diagnosis_*.txt, forensics\).

 RUN (as a window, no console):
   powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\path\NetDiagPro-GUI.ps1"
 Or just build it to an .exe with the updated build script (-noConsole).
=====================================================================
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------
#  Shared state between the UI thread and the worker thread.
#  The worker NEVER touches UI controls - it only writes here.
#  A UI timer polls this table and updates the screen.
# ---------------------------------------------------------------
$sync = [hashtable]::Synchronized(@{
    Running    = $false
    StopFlag   = $false
    Done       = $false
    Mode       = ''
    PlanMbps   = 1000
    BaseDir    = (Join-Path $env:USERPROFILE 'Desktop\NetDiag')
    # progress
    OverallPct = 0
    EtaSec     = 0
    ElapsedSec = 0
    PhaseLabel = 'Idle'
    Marquee    = $false
    # live stats
    RouterLoss = 0
    NetLoss    = 0
    Worst      = 0
    Speed      = -1
    Latency    = -1
    # output line queue (worker enqueues, UI drains)
    Out        = ([System.Collections.Queue]::Synchronized((New-Object System.Collections.Queue)))
})
New-Item -Path $sync.BaseDir -ItemType Directory -Force | Out-Null

# ===============================================================
#  WORKER  - fully self-contained; runs in a background runspace.
#  Takes ($sync, $cfg). Defines its own helpers so it needs nothing
#  from the parent scope.
# ===============================================================
$workerSB = {
    param($sync, $cfg)

    $ErrorActionPreference = 'Stop'
    [Net.ServicePointManager]::SecurityProtocol       = [Net.SecurityProtocolType]::Tls12
    [Net.ServicePointManager]::DefaultConnectionLimit = 256

    $pinger = New-Object System.Net.NetworkInformation.Ping

    function emit { param($t) $sync.Out.Enqueue([string]$t) }
    function downResult { [pscustomobject]@{ Up=$false; Min=-1; Avg=-1; Max=-1; Jitter=-1; Loss=100 } }

    function pingStats {
        param($target, $count = 5, $timeout = 1000)
        if([string]::IsNullOrWhiteSpace($target)){ return (downResult) }
        $times = New-Object System.Collections.Generic.List[int]
        $sent=0; $recv=0
        for($i=0; $i -lt $count; $i++){
            $sent++
            try { $r = $pinger.Send($target,$timeout); if($r.Status -eq 'Success'){ $recv++; $times.Add([int]$r.RoundtripTime) } } catch {}
        }
        $loss=[int][math]::Round((($sent-$recv)/[math]::Max(1,$sent))*100,0)
        if($times.Count -gt 0){
            $mn=($times|Measure-Object -Minimum).Minimum
            $mx=($times|Measure-Object -Maximum).Maximum
            $av=[int](($times|Measure-Object -Average).Average)
            [pscustomobject]@{ Up=$true; Min=$mn; Avg=$av; Max=$mx; Jitter=($mx-$mn); Loss=$loss }
        } else { downResult }
    }

    function isPrivate { param($ip) ($ip -match '^10\.') -or ($ip -match '^192\.168\.') -or ($ip -match '^172\.(1[6-9]|2[0-9]|3[01])\.') }
    function isCgnat   { param($ip) $ip -match '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.' }
    function isApipa   { param($ip) $ip -match '^169\.254\.' }

    function ipInfo {
        try { $c = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1 } catch { $c=$null }
        if(-not $c){ return [pscustomobject]@{ Adapter=''; IP='0.0.0.0'; Gateway=''; Dns=@(); IsApipa=$true } }
        $a=($c.IPv4Address.IPAddress|Select-Object -First 1); $g=$c.IPv4DefaultGateway.NextHop
        $d=@($c.DNSServer|Where-Object{$_.AddressFamily -eq 2}|ForEach-Object{$_.ServerAddresses})
        [pscustomobject]@{ Adapter=[string]$c.InterfaceAlias; IP=[string]$a; Gateway=[string]$g; Dns=$d; IsApipa=(isApipa([string]$a)) }
    }

    function parseSpeedToBps {
        param($val)
        if($null -eq $val){ return [int64]0 }
        # already numeric (Int64/UInt64/double) -> just cast
        if($val -is [int64] -or $val -is [uint64] -or $val -is [int] -or $val -is [double]){ return [int64]$val }
        $s = [string]$val
        # pure digits -> raw bps
        if($s -match '^\s*\d+\s*$'){ return [int64]$s.Trim() }
        # formatted like "1 Gbps", "2.5 Gbps", "100 Mbps", "1000 Mbps", "10 Gbps"
        $m = [regex]::Match($s, '([\d\.]+)\s*([GMK]?)bps')
        if($m.Success){
            $num = [double]$m.Groups[1].Value
            switch($m.Groups[2].Value.ToUpper()){
                'G'     { return [int64]($num * 1e9) }
                'M'     { return [int64]($num * 1e6) }
                'K'     { return [int64]($num * 1e3) }
                default { return [int64]$num }
            }
        }
        return [int64]0
    }

    function linkInfo {
        try { $a = Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' } | Select-Object -First 1 } catch { $a=$null }
        if(-not $a){ return $null }
        # $a.Speed is the raw bits-per-second integer on most builds; LinkSpeed may be a
        # pretty string like "1 Gbps". Try Speed first, then fall back to parsing LinkSpeed.
        $bps = [int64]0
        try { if($null -ne $a.Speed){ $bps = parseSpeedToBps $a.Speed } } catch {}
        if($bps -le 0){ try { $bps = parseSpeedToBps $a.LinkSpeed } catch {} }
        $disp = if($bps -ge 1000000000){ '{0} Gbps' -f [math]::Round($bps/1e9,1) }
                elseif($bps -gt 0){ '{0} Mbps' -f [int]($bps/1e6) }
                else { [string]$a.LinkSpeed }
        [pscustomobject]@{ Name=[string]$a.Name; Display=$disp; Bps=$bps; State=[string]$a.MediaConnectionState; Is25G=($bps -ge 2000000000 -and $bps -lt 3000000000) }
    }

    function mtuOk {
        try {
            $p=New-Object System.Net.NetworkInformation.Ping
            $o=New-Object System.Net.NetworkInformation.PingOptions; $o.DontFragment=$true
            $b=New-Object byte[] 1472
            $r=$p.Send('8.8.8.8',2500,$b,$o)
            switch($r.Status){ 'Success'{$true} 'PacketTooBig'{$false} default{$null} }
        } catch { $null }
    }

    function dnsResolvers {
        $out=@()
        foreach($s in @(@{N='System DNS';S=$null},@{N='Cloudflare';S='1.1.1.1'},@{N='Google';S='8.8.8.8'})){
            $sw=[Diagnostics.Stopwatch]::StartNew(); $ok=$false
            try {
                if($s.S){ Resolve-DnsName -Name 'www.google.com' -Server $s.S -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Out-Null }
                else    { [System.Net.Dns]::GetHostEntry('www.google.com') | Out-Null }
                $ok=$true
            } catch {}
            $sw.Stop()
            $out += [pscustomobject]@{ Name=$s.N; Ok=$ok; Ms=[int]$sw.Elapsed.TotalMilliseconds }
        }
        $out
    }

    function traceInfo {
        try { $raw = & tracert -d -h 8 -w 600 8.8.8.8 2>&1 | Out-String } catch { $raw='' }
        $hops=@()
        foreach($l in ($raw -split "`n")){ $m=[regex]::Match($l,'(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})'); if($m.Success){ $hops+=$m.Groups[1].Value } }
        $lead=0; foreach($h in $hops){ if(isPrivate $h){$lead++} else {break} }
        $cg=$false; foreach($h in $hops){ if(isCgnat $h){$cg=$true} }
        [pscustomobject]@{ Hops=$hops; DoubleNat=($lead -ge 2); Cgnat=$cg }
    }

    # multi-stream speed test; reports phase progress into $sync as it runs
    function speedTest {
        param($streams=6, $seconds=12, $phaseBaseElapsed=0, $phaseTotal=1)
        $streams=[math]::Max(1,[math]::Min(16,$streams)); $seconds=[math]::Max(3,$seconds)
        $urls=@('https://speed.cloudflare.com/__down?bytes=10000000000','https://speed.hetzner.de/100MB.bin','http://speedtest.tele2.net/100MB.zip')
        $shared=[hashtable]::Synchronized(@{}); for($i=0;$i -lt $streams;$i++){ $shared["bytes_$i"]=[int64]0; $shared["err_$i"]='' }; $shared['stopflag']=$false
        $pool=$null; $rs=@()
        try {
            $pool=[runspacefactory]::CreateRunspacePool(1,$streams); $pool.Open()
            $sb={
                param($urls,$shared,$slot,$errslot)
                # TLS must be set INSIDE the child runspace - it does not inherit the parent setting
                try { [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls } catch {}
                [Net.ServicePointManager]::DefaultConnectionLimit=256
                $local=[int64]0; $lastErr=''
                foreach($url in $urls){
                    if($shared['stopflag']){ break }
                    try {
                        $req=[System.Net.HttpWebRequest]::Create($url)
                        $req.Proxy=[System.Net.WebRequest]::GetSystemWebProxy()    # use Windows proxy if one is set
                        $req.Timeout=15000; $req.ReadWriteTimeout=5000; $req.KeepAlive=$false
                        $req.AllowAutoRedirect=$true; $req.UserAgent='NetDiagPro'
                        $resp=$req.GetResponse(); $st=$resp.GetResponseStream(); $buf=New-Object byte[] 131072
                        while(-not $shared['stopflag']){ $n=$st.Read($buf,0,$buf.Length); if($n -le 0){break}; $local+=$n; $shared[$slot]=$local }
                        $st.Close(); $resp.Close()
                        if($local -gt 0){ break }    # this URL worked; stop trying fallbacks
                    } catch { $lastErr=$_.Exception.Message }
                }
                $shared[$slot]=$local
                if($local -le 0 -and $lastErr){ $shared[$errslot]=$lastErr }
            }
            for($i=0;$i -lt $streams;$i++){
                $ps=[powershell]::Create(); $ps.RunspacePool=$pool
                [void]$ps.AddScript($sb).AddArgument($urls).AddArgument($shared).AddArgument("bytes_$i").AddArgument("err_$i")
                $rs+=[pscustomobject]@{PS=$ps;H=$ps.BeginInvoke()}
            }
            Start-Sleep -Seconds 2
            $slotNames=@(); for($k=0;$k -lt $streams;$k++){ $slotNames+="bytes_$k" }
            $sumAt={ $t=[int64]0; foreach($k in $slotNames){ $t += [int64]$shared[$k] }; $t }
            $startBytes=& $sumAt
            $sw=[Diagnostics.Stopwatch]::StartNew(); $loadLat=New-Object System.Collections.Generic.List[int]
            while($sw.Elapsed.TotalSeconds -lt $seconds){
                if($sync.StopFlag){ break }
                $frac=$sw.Elapsed.TotalSeconds/$seconds
                $sync.OverallPct=[int]([math]::Min(100,(($phaseBaseElapsed+$frac*$phaseTotal)/[math]::Max(1,$sync._tTotal))*100))
                $sync.EtaSec=[int][math]::Max(0,$sync._tTotal-($phaseBaseElapsed+$frac*$phaseTotal))
                try { $pr=$pinger.Send('8.8.8.8',800); if($pr.Status -eq 'Success'){ $loadLat.Add([int]$pr.RoundtripTime) } } catch {}
                Start-Sleep -Milliseconds 400
            }
            $elapsed=[math]::Max(1.0,$sw.Elapsed.TotalSeconds); $endBytes=& $sumAt; $shared['stopflag']=$true; $sw.Stop()
            foreach($r in $rs){ try { [void]$r.H.AsyncWaitHandle.WaitOne(8000); [void]$r.PS.EndInvoke($r.H) } catch {}; try { $r.PS.Dispose() } catch {} }
            $measured=$endBytes-$startBytes
            if($measured -le 0){
                $err=''; for($k=0;$k -lt $streams;$k++){ $e=[string]$shared["err_$k"]; if($e -ne ''){ $err=$e; break } }
                if(-not $err){ $err='no data received (endpoint may be blocked on this network)' }
                return [pscustomobject]@{Mbps=-1;LoadedLatency=-1;GB=0;Err=$err}
            }
            $mbps=[int][math]::Round(($measured*8)/($elapsed*1000000),0)
            $lat= if($loadLat.Count){ [int](($loadLat|Measure-Object -Average).Average) } else { -1 }
            [pscustomobject]@{ Mbps=$mbps; LoadedLatency=$lat; GB=[math]::Round($measured/1GB,2); Err='' }
        } catch { [pscustomobject]@{Mbps=-1;LoadedLatency=-1;GB=0;Err=$_.Exception.Message} }
        finally {
            if($shared){ $shared['stopflag']=$true }
            foreach($r in $rs){ try { $r.PS.Dispose() } catch {} }
            if($pool){ try { $pool.Close(); $pool.Dispose() } catch {} }
        }
    }

    function saveForensics {
        param($why)
        try {
            $ts=Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
            $dir=Join-Path (Join-Path $sync.BaseDir 'forensics') ("${ts}_${why}")
            New-Item -Path $dir -ItemType Directory -Force | Out-Null
            Start-Job -ArgumentList $dir -ScriptBlock { param($d) & tracert -d -h 15 -w 800 8.8.8.8 | Out-File (Join-Path $d 'tracert.txt') } | Out-Null
            ipconfig /all                              | Out-File (Join-Path $dir 'ipconfig.txt')
            netstat -ano                               | Out-File (Join-Path $dir 'netstat.txt')
            Get-NetAdapter | Format-Table -AutoSize    | Out-File (Join-Path $dir 'adapters.txt')
            wevtutil qe System /c:200 /rd:true /f:text | Out-File (Join-Path $dir 'system_eventlog.txt')
            $dir
        } catch { '(forensics failed)' }
    }

    # ---- findings ----
    $findings = New-Object System.Collections.ArrayList
    function addFinding { param($sev,$title,$detail,$action) [void]$findings.Add([pscustomobject]@{Sev=$sev;Title=$title;Detail=$detail;Action=$action}) }

    function diagnose {
        param($mode,$ip,$link,$routerLoss,$worst,$full,$jit,$netLat,$dns,$speed,$idleLat,$mtu,$trace,$plan)
        if($ip.IsApipa){ addFinding 'CRIT' "No DHCP lease (APIPA $($ip.IP))" 'PC never got a real IP.' 'Reboot the device you plug into; if direct to modem, power-cycle the modem.' }
        if($routerLoss -ge 100){ addFinding 'CRIT' 'Gateway unreachable' "No probes to $($ip.Gateway) returned." 'Check cable/port or restart the Deco.' }
        elseif($routerLoss -gt 0){ addFinding 'HIGH' 'Local packet loss (PC to router)' "$routerLoss% loss to your gateway." 'Swap the PC-to-Deco cable; try another port.' }
        if($worst -gt 0 -and $routerLoss -eq 0){
            $sev= if($worst -ge 10){'HIGH'}else{'MED'}
            addFinding $sev 'Upstream packet loss (modem / coax / ISP)' "$worst% worst-case loss to the internet while the router showed 0% - drops start after your equipment." 'Spectrum-side fault: request a tech visit + modem swap; ask them to read signal levels and uncorrectable counts.'
        }
        if($full -gt 0){ addFinding 'HIGH' "Full outage(s): $full check(s) at 100% loss" 'Internet fully unreachable in one or more windows.' 'Forensics auto-saved - see the forensics folder.' }
        $sys=$dns|Where-Object{$_.Name -eq 'System DNS'}|Select-Object -First 1
        $pub=($dns|Where-Object{$_.Name -ne 'System DNS' -and $_.Ok}).Count -gt 0
        if($sys -and -not $sys.Ok -and $pub){ addFinding 'HIGH' 'DNS failing on configured server' 'System DNS failed but public DNS resolved fine.' 'Set DNS to 1.1.1.1 / 8.8.8.8 in the Deco app.' }
        elseif($sys -and $sys.Ok -and $sys.Ms -gt 200){ addFinding 'MED' "Slow DNS ($($sys.Ms) ms)" 'Lookups sluggish; pages feel slow to start.' 'Switch DNS to 1.1.1.1.' }
        if($jit -ge 40){ addFinding 'MED' "High jitter ($jit ms)" 'Latency bounces around - hurts calls and games.' 'Usually the same cause as loss; report together.' }
        if($netLat -ge 120){ addFinding 'MED' "Elevated idle latency ($netLat ms)" 'Higher than expected at idle.' 'Compare with under-load latency.' }
        if($speed -and $idleLat -ge 0 -and $speed.LoadedLatency -ge 0){
            $add=$speed.LoadedLatency-$idleLat
            if($add -ge 60){ addFinding 'MED' "Bufferbloat (+$add ms under load)" "Latency rises from ${idleLat}ms idle to $($speed.LoadedLatency)ms while downloading." 'Enable Smart Queue Management (SQM/QoS) in the Deco app.' }
        }
        if($speed -and $speed.Mbps -ge 0){
            if($plan -gt 0){
                $pct=[int][math]::Round(($speed.Mbps/$plan)*100,0)
                if($pct -lt 50){ addFinding 'HIGH' "Speed below plan ($($speed.Mbps) Mbps = $pct% of $plan)" 'Well under what you pay for on a multi-stream test.' 'If otherwise clean, suspect provisioning or the 2.5G/EEE NIC link.' }
                else { addFinding 'OK' "Speed healthy ($($speed.Mbps) Mbps, $pct% of plan)" '' '' }
            } else { addFinding 'OK' "Download speed: $($speed.Mbps) Mbps" '' '' }
        }
        if($link -and $mode -eq 'modem' -and $link.Is25G -and $worst -gt 0){ addFinding 'MED' '2.5G NIC link suspected (Realtek/EEE)' "Linked at $($link.Display) directly to modem AND showing loss." 'Device Manager > NIC > Advanced: disable Energy-Efficient/Green Ethernet, or force 1.0 Gbps Full Duplex; re-test.' }
        if($trace){
            if($trace.DoubleNat){ addFinding 'MED' 'Double-NAT detected' 'Both modem and Deco appear to route.' 'Put the modem in bridge mode (Spectrum can do this remotely).' }
            if($trace.Cgnat){ addFinding 'LOW' 'CGNAT in path' 'Spectrum shares your public IP - blocks inbound port-forwarding.' 'Ask for a dedicated public IP only if you host inbound services.' }
        }
        if($mtu -eq $false){ addFinding 'MED' 'Reduced path MTU (fragmentation)' '1500-byte packets fragment; some apps fail oddly.' 'Set Deco WAN MTU to 1492.' }
        if(-not ($findings|Where-Object{$_.Sev -ne 'OK'})){ addFinding 'OK' 'No faults detected this window' 'Everything measured clean. If the fault is intermittent, run the Deco monitor for a few hours.' '' }
    }

    function writeDiagnosis {
        param($header)
        $file=Join-Path $sync.BaseDir ("diagnosis_{0}.txt" -f (Get-Date -f 'yyyy-MM-dd_HH-mm-ss'))
        $header | Out-File $file -Encoding utf8
        emit ''; emit '===== DIAGNOSIS ====='
        $order=@{CRIT=0;HIGH=1;MED=2;LOW=3;OK=4}
        foreach($f in ($findings|Sort-Object {$order[$_.Sev]})){
            emit ("[{0}] {1}" -f $f.Sev,$f.Title)
            if($f.Detail){ emit ("      {0}" -f $f.Detail) }
            if($f.Action){ emit ("      -> {0}" -f $f.Action) }
            ("[{0}] {1}`r`n     {2}`r`n     -> {3}`r`n" -f $f.Sev,$f.Title,$f.Detail,$f.Action) | Out-File $file -Append -Encoding utf8
        }
        emit ("Verdict saved: {0}" -f $file)
    }

    # ---- lightweight, non-blocking pre-flight (reports, never prompts) ----
    function preflight {
        param($mode,$ip,$link)
        emit '--- Pre-flight checks ---'
        $vpn=@('nordvpn','nordvpnd','expressvpn','mullvad-daemon','protonvpn','openvpn','wireguard','tailscale','tailscaled','windscribe','surfshark','pia-client')
        try { $v=Get-Process -ErrorAction SilentlyContinue|Where-Object{$vpn -contains $_.Name.ToLower()}; if($v){ emit ("[WARN] VPN running: "+(($v.Name|Select-Object -Unique) -join ', ')+" - results reflect the VPN, not your line") } else { emit '[ OK ] No VPN detected' } } catch {}
        if($link){
            try {
                $s1=Get-NetAdapterStatistics -Name $link.Name -ErrorAction Stop; Start-Sleep -Seconds 2; $s2=Get-NetAdapterStatistics -Name $link.Name -ErrorAction Stop
                $rx=[math]::Round((($s2.ReceivedBytes-$s1.ReceivedBytes)*8)/(2*1MB),1); $tx=[math]::Round((($s2.SentBytes-$s1.SentBytes)*8)/(2*1MB),1)
                if($rx -gt 20 -or $tx -gt 20){ emit "[WARN] Link already busy (RX $rx / TX $tx Mbps) - will skew results" } else { emit "[ OK ] Link idle (RX $rx / TX $tx Mbps)" }
                if(($s2.ReceivedErrors+$s2.OutboundErrors) -gt 0){ emit "[WARN] NIC errors: Recv $($s2.ReceivedErrors) / Send $($s2.OutboundErrors)" } else { emit '[ OK ] No NIC errors' }
            } catch {}
        }
        $heavy=@('steam','EpicGamesLauncher','Battle.net','discord','OneDrive','Dropbox','qbittorrent','utorrent','BitTorrent','EADesktop')
        try { $h=Get-Process -ErrorAction SilentlyContinue|Where-Object{$heavy -contains $_.Name}|Select-Object -ExpandProperty Name -Unique; if($h){ emit ("[WARN] Heavy apps open: "+($h -join ', ')) } else { emit '[ OK ] No heavy apps' } } catch {}
        try { $pe=(Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop).ProxyEnable; if($pe -eq 1){ emit '[WARN] System proxy enabled - skews web/speed/DNS' } else { emit '[ OK ] No system proxy' } } catch {}
        if($ip.Gateway){ if((pingStats $ip.Gateway 2 1000).Up){ emit '[ OK ] ICMP to gateway works' } else { emit '[WARN] Cannot ping gateway - ping tests may show false failures' } }
        emit ''
    }

    # ======================= run a mode =======================
    try {
        $ip=ipInfo; $link=linkInfo
        $plan=[int]$cfg.PlanMbps
        emit ("Adapter : {0}" -f $ip.Adapter)
        emit ("IP      : {0}" -f $ip.IP)
        emit ("Gateway : {0}" -f $ip.Gateway)
        if($link){ emit ("Link    : {0} ({1})" -f $link.Display,$link.State) }
        emit ''

        if($cfg.Mode -eq 'sweep'){
            # phase budget (seconds) for an accurate overall bar + ETA
            $tSetup=20; $tSpeed=16; $tSample=[math]::Max(30,(5*60)-$tSetup-$tSpeed-5)
            $sync._tTotal=$tSetup+$tSpeed+$tSample
            $sync.Marquee=$false

            $sync.PhaseLabel='Pre-flight + setup checks'
            $sync.OverallPct=0; $sync.EtaSec=$sync._tTotal
            preflight 'sweep' $ip $link

            emit '--- Phase 1/4: setup ---'
            $idle=pingStats '1.1.1.1' 8 1000; $idleLat= if($idle.Up){$idle.Avg}else{-1}; emit ("idle latency : $idleLat ms")
            $mtu=mtuOk; emit ("MTU 1500 ok  : " + $(if($mtu -eq $true){'yes'}elseif($mtu -eq $false){'NO (reduced)'}else{'inconclusive'}))
            $dns=dnsResolvers; foreach($d in $dns){ emit ("DNS {0,-12} {1}" -f $d.Name,$(if($d.Ok){"$($d.Ms) ms"}else{'FAIL'})) }
            $trace=traceInfo; emit ("double-NAT : $($trace.DoubleNat)   CGNAT : $($trace.Cgnat)")
            $sync.OverallPct=[int](($tSetup/$sync._tTotal)*100); $sync.EtaSec=$sync._tTotal-$tSetup

            emit ''; emit '--- Phase 2/4: speed test (6 streams + bufferbloat) ---'
            $sync.PhaseLabel='Speed test (saturating link ~1-2 GB)'
            $speed=speedTest 6 12 $tSetup $tSpeed
            if($speed.Mbps -ge 0){
                $sync.Speed=$speed.Mbps; $sync.Latency=$speed.LoadedLatency
                $bb= if($speed.LoadedLatency -ge 0 -and $idleLat -ge 0){$speed.LoadedLatency-$idleLat}else{-1}
                emit ("download : {0} Mbps" -f $speed.Mbps); emit ("latency  : {0}ms idle -> {1}ms load (bufferbloat +{2}ms)" -f $idleLat,$speed.LoadedLatency,$bb); emit ("data used: {0} GB" -f $speed.GB)
            } else { emit ('speed test failed: ' + $(if($speed.Err){$speed.Err}else{'no data'})) }

            emit ''; emit "--- Phase 3/4: sustained sampling (${tSample}s) ---"
            $sync.PhaseLabel='Sampling for intermittent loss'
            $rSum=0;$nSum=0;$jSum=0;$lSum=0;$cnt=0;$full=0;$worst=0
            $pStart=Get-Date; $pEnd=$pStart.AddSeconds($tSample); $base=$tSetup+$tSpeed
            while((Get-Date) -lt $pEnd){
                if($sync.StopFlag){ emit '(stopped by user)'; break }
                $r=pingStats $ip.Gateway; $n=downResult
                foreach($t in @('1.1.1.1','8.8.8.8')){ $p=pingStats $t; if($p.Up){$n=$p;break}else{$n=$p} }
                $cnt++; $rSum+=$r.Loss; $nSum+=$n.Loss; $jSum+=[math]::Max(0,$n.Jitter); $lSum+=[math]::Max(0,$n.Avg)
                if($n.Loss -ge 100){$full++}; if($n.Loss -gt $worst){$worst=$n.Loss}
                $sync.RouterLoss=$r.Loss; $sync.NetLoss=$n.Loss; $sync.Worst=$worst; $sync.Latency=$n.Avg
                emit ("[{0}] router {1,3}%  internet {2,3}%  {3}ms jit{4}" -f (Get-Date -f HH:mm:ss),$r.Loss,$n.Loss,$n.Avg,$n.Jitter)
                $pe=((Get-Date)-$pStart).TotalSeconds
                $sync.OverallPct=[int]([math]::Min(100,(($base+$pe)/$sync._tTotal)*100))
                $sync.EtaSec=[int][math]::Max(0,$sync._tTotal-($base+$pe))
                Start-Sleep -Seconds 3
            }
            $rLoss=[int][math]::Round($rSum/[math]::Max(1,$cnt),0); $nLoss=[int][math]::Round($nSum/[math]::Max(1,$cnt),0)
            $jit=[int][math]::Round($jSum/[math]::Max(1,$cnt),0); $netLat=[int][math]::Round($lSum/[math]::Max(1,$cnt),0)
            emit ("avg router {0}% / internet {1}% / worst {2}% / full-drops {3} / jitter {4}ms" -f $rLoss,$nLoss,$worst,$full,$jit)

            $sync.PhaseLabel='Diagnosing'; $sync.OverallPct=99
            diagnose 'sweep' $ip $link $rLoss $worst $full $jit $netLat $dns $speed $idleLat $mtu $trace $plan
            writeDiagnosis ("NetDiagPro SWEEP $(Get-Date)`r`nPlan $plan Mbps | Gateway $($ip.Gateway)`r`n")
            $sync.OverallPct=100; $sync.EtaSec=0; $sync.PhaseLabel='Done'
        }
        else {
            # monitor (deco/modem): open-ended -> animated bar
            $mode=$cfg.Mode; $sync.Marquee=$true; $sync.PhaseLabel=("Monitoring ($mode)")
            $csv=Join-Path $sync.BaseDir ("{0}_log.csv" -f $mode); $outLog=Join-Path $sync.BaseDir 'outages.log'
            if(-not (Test-Path $csv)){ 'Timestamp,Mode,RouterLoss,RouterAvg,NetLoss,NetAvg,NetJitter,DnsMs,SpeedMbps,Verdict' | Out-File $csv -Encoding utf8 }
            preflight $mode $ip $link
            if($mode -eq 'modem'){ emit 'DIRECT-TO-MODEM: house internet is down while this runs.' }
            emit ("Logging to $csv"); emit ''

            $cycle=0;$down=0;$inOut=$false;$outStart=$null;$outType=$null
            $rSum=0;$nSum=0;$jSum=0;$lSum=0;$full=0;$worst=0; $speeds=New-Object System.Collections.Generic.List[int]
            $start=Get-Date
            while(-not $sync.StopFlag){
                $cycle++
                $r=pingStats $ip.Gateway; $n=downResult
                foreach($t in @('1.1.1.1','8.8.8.8')){ $p=pingStats $t; if($p.Up){$n=$p;break}else{$n=$p} }
                $dnsMs=-1; try { $sw=[Diagnostics.Stopwatch]::StartNew(); [System.Net.Dns]::GetHostEntry('www.google.com')|Out-Null; $sw.Stop(); $dnsMs=[int]$sw.Elapsed.TotalMilliseconds } catch {}
                $spVal=$null
                if($cycle % 24 -eq 1){ $sp=speedTest 4 8 0 1; $spVal=$sp.Mbps; if($sp.Mbps -ge 0){ $speeds.Add($sp.Mbps); $sync.Speed=$sp.Mbps } }
                $rSum+=$r.Loss;$nSum+=$n.Loss;$jSum+=[math]::Max(0,$n.Jitter);$lSum+=[math]::Max(0,$n.Avg)
                if($n.Loss -ge 100){$full++}; if($n.Loss -gt $worst){$worst=$n.Loss}
                $sync.RouterLoss=$r.Loss; $sync.NetLoss=$n.Loss; $sync.Worst=$worst; $sync.Latency=$n.Avg
                $sync.ElapsedSec=[int]((Get-Date)-$start).TotalSeconds
                $verdict='OK'
                if(-not $r.Up){$verdict='ROUTER DOWN'} elseif(-not $n.Up){$verdict='INTERNET DOWN (upstream)'}
                elseif($n.Loss -gt 0 -and $r.Loss -eq 0){$verdict="UPSTREAM LOSS $($n.Loss)%"} elseif($r.Loss -gt 0){$verdict="LOCAL LOSS $($r.Loss)%"}
                elseif($dnsMs -lt 0){$verdict='DNS FAIL'} elseif($n.Jitter -ge 40){$verdict="JITTER $($n.Jitter)ms"}
                $sTxt= if($null -ne $spVal -and $spVal -ge 0){"  spd:${spVal}Mbps"}else{''}
                emit ("[{0}] R:{1,3}% N:{2,3}% {3}ms jit{4}{5}  {6}" -f (Get-Date -f HH:mm:ss),$r.Loss,$n.Loss,$n.Avg,$n.Jitter,$sTxt,$verdict)
                ("{0},{1},{2},{3},{4},{5},{6},{7},{8},`"{9}`"" -f (Get-Date -f 'HH:mm:ss'),$mode,$r.Loss,$r.Avg,$n.Loss,$n.Avg,$n.Jitter,$dnsMs,$(if($null -ne $spVal -and $spVal -ge 0){$spVal}else{''}),$verdict) | Out-File $csv -Append -Encoding utf8
                $bad=(-not $n.Up) -or ($n.Loss -ge 40) -or (-not $r.Up)
                if($bad){$down++}else{$down=0}
                if(-not $inOut -and $down -ge 2){ $inOut=$true; $outStart=Get-Date; $outType= if(-not $r.Up){'ROUTER_DOWN'}elseif(-not $n.Up){'WAN_DOWN'}else{'PARTIAL_LOSS'}; emit ("   !! EPISODE START [$outType] - capturing forensics"); $fdir=saveForensics $outType; ("{0}`tSTART [{1}]`t{2}" -f (Get-Date -f 'yyyy-MM-dd HH:mm:ss'),$outType,$fdir)|Out-File $outLog -Append -Encoding utf8 }
                if($inOut -and -not $bad){ $dur=New-TimeSpan -Start $outStart -End (Get-Date); emit ("   .. episode end [$outType] duration $($dur.ToString())"); ("{0}`tEND   [{1}]`tduration {2}" -f (Get-Date -f 'yyyy-MM-dd HH:mm:ss'),$outType,$dur.ToString())|Out-File $outLog -Append -Encoding utf8; $inOut=$false;$outType=$null }
                for($w=0; $w -lt 5; $w++){ if($sync.StopFlag){break}; Start-Sleep -Seconds 1 }
            }
            emit ''; emit 'Stopping - running final checks for the diagnosis...'
            $sync.Marquee=$false; $sync.PhaseLabel='Diagnosing'; $sync.OverallPct=99
            $fDns=dnsResolvers; $fMtu=mtuOk; $fTrace=traceInfo
            $rLoss=[int][math]::Round($rSum/[math]::Max(1,$cycle),0); $nLoss=[int][math]::Round($nSum/[math]::Max(1,$cycle),0)
            $jit=[int][math]::Round($jSum/[math]::Max(1,$cycle),0); $netLat=[int][math]::Round($lSum/[math]::Max(1,$cycle),0)
            $avgSp= if($speeds.Count){ [pscustomobject]@{Mbps=[int](($speeds|Measure-Object -Average).Average);LoadedLatency=-1} } else { $null }
            $mins=[int]((Get-Date)-$start).TotalMinutes
            emit ("SUMMARY: $mins min, $cycle checks | router avg $rLoss% | internet avg $nLoss% | worst $worst% | full-drops $full | jitter $jit ms")
            diagnose $mode $ip $link $rLoss $worst $full $jit $netLat $fDns $avgSp $netLat $fMtu $fTrace $plan
            writeDiagnosis ("NetDiagPro $mode MONITOR $mins min, $cycle checks $(Get-Date)`r`n")
            $sync.OverallPct=100; $sync.EtaSec=0; $sync.PhaseLabel='Done'
        }
    } catch {
        emit ''; emit ("ERROR: {0}" -f $_.Exception.Message)
        emit ("  at line {0}" -f $_.InvocationInfo.ScriptLineNumber)
    } finally {
        $sync.Running=$false; $sync.Done=$true
    }
}

# ===============================================================
#  start / stop the worker
# ===============================================================
$script:rsPool = $null
$script:psWorker = $null
$script:hWorker = $null

function Start-Worker {
    param($mode)
    if($sync.Running){ return }
    # clear state
    $sync.StopFlag=$false; $sync.Done=$false; $sync.Running=$true
    $sync.Mode=$mode; $sync.OverallPct=0; $sync.EtaSec=0; $sync.ElapsedSec=0
    $sync.RouterLoss=0; $sync.NetLoss=0; $sync.Worst=0; $sync.Speed=-1; $sync.Latency=-1
    $sync.PhaseLabel='Starting...'; $sync.Marquee=$false
    while($sync.Out.Count -gt 0){ [void]$sync.Out.Dequeue() }

    $cfg = @{ Mode=$mode; PlanMbps=[int]$numPlan.Value }
    $script:rsPool = [runspacefactory]::CreateRunspace()
    $script:rsPool.ApartmentState='MTA'
    $script:rsPool.Open()
    $script:psWorker = [powershell]::Create()
    $script:psWorker.Runspace = $script:rsPool
    [void]$script:psWorker.AddScript($workerSB).AddArgument($sync).AddArgument($cfg)
    $script:hWorker = $script:psWorker.BeginInvoke()
}

function Stop-Worker { $sync.StopFlag = $true }

function Cleanup-Worker {
    try { if($script:psWorker -and $script:hWorker){ [void]$script:psWorker.EndInvoke($script:hWorker) } } catch {}
    try { if($script:psWorker){ $script:psWorker.Dispose() } } catch {}
    try { if($script:rsPool){ $script:rsPool.Close(); $script:rsPool.Dispose() } } catch {}
    $script:psWorker=$null; $script:hWorker=$null; $script:rsPool=$null
}

# ===============================================================
#  build the window
# ===============================================================
$form = New-Object System.Windows.Forms.Form
$form.Text='NetDiagPro'
$form.Size=New-Object System.Drawing.Size(760,620)
$form.StartPosition='CenterScreen'
$form.BackColor=[System.Drawing.Color]::FromArgb(13,17,23)
$form.ForeColor=[System.Drawing.Color]::FromArgb(230,237,243)
$form.Font=New-Object System.Drawing.Font('Segoe UI',9)
$form.MinimumSize=New-Object System.Drawing.Size(680,520)

$title=New-Object System.Windows.Forms.Label
$title.Text='NetDiagPro'
$title.Font=New-Object System.Drawing.Font('Segoe UI',15,[System.Drawing.FontStyle]::Bold)
$title.ForeColor=[System.Drawing.Color]::FromArgb(88,166,255)
$title.Location=New-Object System.Drawing.Point(16,12)
$title.AutoSize=$true
$form.Controls.Add($title)

$planLbl=New-Object System.Windows.Forms.Label
$planLbl.Text='Plan (Mbps):'
$planLbl.Location=New-Object System.Drawing.Point(520,18)
$planLbl.AutoSize=$true
$form.Controls.Add($planLbl)

$numPlan=New-Object System.Windows.Forms.NumericUpDown
$numPlan.Location=New-Object System.Drawing.Point(610,15)
$numPlan.Size=New-Object System.Drawing.Size(110,24)
$numPlan.Minimum=1; $numPlan.Maximum=100000; $numPlan.Value=1000; $numPlan.Increment=100
$numPlan.BackColor=[System.Drawing.Color]::FromArgb(22,27,34)
$numPlan.ForeColor=[System.Drawing.Color]::FromArgb(230,237,243)
$form.Controls.Add($numPlan)

# buttons
function New-Btn { param($text,$x,$w,$color)
    $b=New-Object System.Windows.Forms.Button
    $b.Text=$text; $b.Location=New-Object System.Drawing.Point($x,48); $b.Size=New-Object System.Drawing.Size($w,36)
    $b.FlatStyle='Flat'; $b.FlatAppearance.BorderSize=0; $b.ForeColor=[System.Drawing.Color]::White
    $b.BackColor=$color; $b.Font=New-Object System.Drawing.Font('Segoe UI',9,[System.Drawing.FontStyle]::Bold)
    $form.Controls.Add($b); $b
}
$btnSweep=New-Btn 'Run Sweep (5 min)' 16 180 ([System.Drawing.Color]::FromArgb(35,134,54))
$btnDeco =New-Btn 'Monitor: Deco' 206 150 ([System.Drawing.Color]::FromArgb(33,99,200))
$btnModem=New-Btn 'Monitor: Modem' 366 150 ([System.Drawing.Color]::FromArgb(130,80,200))
$btnStop =New-Btn 'Stop' 526 90 ([System.Drawing.Color]::FromArgb(170,60,55))
$btnStop.Enabled=$false
$btnFolder=New-Btn 'Results' 626 94 ([System.Drawing.Color]::FromArgb(60,66,74))

# phase label + ETA
$phaseLbl=New-Object System.Windows.Forms.Label
$phaseLbl.Text='Idle'
$phaseLbl.Location=New-Object System.Drawing.Point(16,96)
$phaseLbl.Size=New-Object System.Drawing.Size(520,20)
$form.Controls.Add($phaseLbl)

$etaLbl=New-Object System.Windows.Forms.Label
$etaLbl.Text=''
$etaLbl.TextAlign='MiddleRight'
$etaLbl.Location=New-Object System.Drawing.Point(540,96)
$etaLbl.Size=New-Object System.Drawing.Size(180,20)
$etaLbl.ForeColor=[System.Drawing.Color]::FromArgb(139,148,158)
$form.Controls.Add($etaLbl)

$bar=New-Object System.Windows.Forms.ProgressBar
$bar.Location=New-Object System.Drawing.Point(16,118)
$bar.Size=New-Object System.Drawing.Size(704,22)
$bar.Style='Continuous'; $bar.Minimum=0; $bar.Maximum=100; $bar.Value=0
$form.Controls.Add($bar)

# live stats strip
$stats=New-Object System.Windows.Forms.Label
$stats.Text=''
$stats.Location=New-Object System.Drawing.Point(16,146)
$stats.Size=New-Object System.Drawing.Size(704,20)
$stats.Font=New-Object System.Drawing.Font('Consolas',9)
$stats.ForeColor=[System.Drawing.Color]::FromArgb(139,148,158)
$form.Controls.Add($stats)

# output box
$box=New-Object System.Windows.Forms.TextBox
$box.Multiline=$true; $box.ReadOnly=$true; $box.ScrollBars='Vertical'
$box.Location=New-Object System.Drawing.Point(16,172)
$box.Size=New-Object System.Drawing.Size(704,376)
$box.BackColor=[System.Drawing.Color]::FromArgb(22,27,34)
$box.ForeColor=[System.Drawing.Color]::FromArgb(210,220,230)
$box.Font=New-Object System.Drawing.Font('Consolas',9)
$box.Anchor=[System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($box)

# ---- helpers to toggle UI ----
function Set-RunningUI { param($running)
    $btnSweep.Enabled = -not $running
    $btnDeco.Enabled  = -not $running
    $btnModem.Enabled = -not $running
    $numPlan.Enabled  = -not $running
    $btnStop.Enabled  = $running
}

function Append-Line { param($t)
    if($box.TextLength -gt 120000){ $box.Text = $box.Text.Substring($box.TextLength-90000) }
    $box.AppendText($t + "`r`n")
}

# ---- button handlers ----
$btnSweep.Add_Click({ Cleanup-Worker; Start-Worker 'sweep'; Set-RunningUI $true })
$btnDeco.Add_Click({  Cleanup-Worker; Start-Worker 'deco';  Set-RunningUI $true })
$btnModem.Add_Click({
    $r=[System.Windows.Forms.MessageBox]::Show('Modem mode plugs logic directly at the modem and will reflect a no-router path. Continue?','Modem monitor',[System.Windows.Forms.MessageBoxButtons]::OKCancel)
    if($r -eq 'OK'){ Cleanup-Worker; Start-Worker 'modem'; Set-RunningUI $true }
})
$btnStop.Add_Click({ Stop-Worker; $btnStop.Enabled=$false; $phaseLbl.Text='Stopping...' })
$btnFolder.Add_Click({ try { Start-Process explorer.exe $sync.BaseDir } catch {} })

# ---- UI timer: drains output + repaints progress, on the UI thread ----
$timer=New-Object System.Windows.Forms.Timer
$timer.Interval=200
$timer.Add_Tick({
    # drain queued output
    $n=0
    while($sync.Out.Count -gt 0 -and $n -lt 200){ Append-Line ([string]$sync.Out.Dequeue()); $n++ }

    # progress bar
    if($sync.Marquee){
        if($bar.Style -ne 'Marquee'){ $bar.Style='Marquee'; $bar.MarqueeAnimationSpeed=30 }
    } else {
        if($bar.Style -ne 'Continuous'){ $bar.Style='Continuous'; $bar.MarqueeAnimationSpeed=0 }
        $v=[int]$sync.OverallPct; if($v -lt 0){$v=0}; if($v -gt 100){$v=100}; $bar.Value=$v
    }

    # phase + eta text
    $phaseLbl.Text=[string]$sync.PhaseLabel
    if($sync.Marquee){
        $el=[int]$sync.ElapsedSec
        $etaLbl.Text=('elapsed {0:00}:{1:00}' -f [int]($el/60),($el%60))
    } elseif($sync.Running -or $sync.OverallPct -gt 0){
        $e=[int]$sync.EtaSec
        $etaLbl.Text=('{0}%   ~{1:00}:{2:00} left' -f [int]$sync.OverallPct,[int]($e/60),($e%60))
    } else { $etaLbl.Text='' }

    # live stats
    $spTxt= if($sync.Speed -ge 0){ "$($sync.Speed) Mbps" } else { '--' }
    $laTxt= if($sync.Latency -ge 0){ "$($sync.Latency) ms" } else { '--' }
    $stats.Text=('router loss {0,3}%   internet loss {1,3}%   worst {2,3}%   speed {3,-9}  latency {4}' -f [int]$sync.RouterLoss,[int]$sync.NetLoss,[int]$sync.Worst,$spTxt,$laTxt)

    # finished?
    if($sync.Done -and -not $sync.Running){
        Set-RunningUI $false
        if($bar.Style -eq 'Marquee'){ $bar.Style='Continuous'; $bar.Value=100 }
        $sync.Done=$false
        Cleanup-Worker
    }
})
$timer.Start()

# graceful close
$form.Add_FormClosing({ $sync.StopFlag=$true; Start-Sleep -Milliseconds 300; Cleanup-Worker })

Set-RunningUI $false
[void]$form.ShowDialog()
