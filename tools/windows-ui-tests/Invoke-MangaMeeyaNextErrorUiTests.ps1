[CmdletBinding()]
param([string]$AppPath=(Join-Path $PSScriptRoot '..\..\bin\Release\net10.0-windows\MangaMeeyaNext.exe'))
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Wait-UI($desc,[scriptblock]$test){$sw=[Diagnostics.Stopwatch]::StartNew();while($sw.Elapsed.TotalSeconds -lt 25){$r=&$test;if($null -ne $r){return $r};Start-Sleep -Milliseconds 100};throw "Timeout: $desc"}
function FindId($w,$id){$c=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::AutomationIdProperty,$id);$w.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$c)}
function FindMenu($w,$name){$t=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::MenuItem);$n=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty,$name);$w.FindFirst([System.Windows.Automation.TreeScope]::Descendants,(New-Object System.Windows.Automation.AndCondition($t,$n)))}
function OpenFile($w,$processId,$path){
 $m=FindMenu $w 'ファイル';$m.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
 (FindMenu $w 'ファイルを開く...').GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
 $d=Wait-UI 'file dialog' {$n=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty,'画像ファイル・書庫を開く');$p=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty,$processId);[System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants,(New-Object System.Windows.Automation.AndCondition($n,$p)))}
 $et=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Edit);$ed=$d.FindAll([System.Windows.Automation.TreeScope]::Descendants,$et);$e=$null
 for($i=0;$i -lt $ed.Count;$i++){if($ed.Item($i).Current.AutomationId -eq '1148'){$e=$ed.Item($i);break}}
 if($null -eq $e -and $ed.Count -gt 0){$e=$ed.Item($ed.Count-1)}
 if($null -eq $e){throw 'Filename edit control missing'}
 $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($path)
 $bt=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Button);$bs=$d.FindAll([System.Windows.Automation.TreeScope]::Descendants,$bt)
 for($i=0;$i -lt $bs.Count;$i++){if($bs.Item($i).Current.Name -match '^(開く|Open)'){$bs.Item($i).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke();return}}
 throw 'Open button missing'
}
function RunCase($w,$label,$summaryNeedle,$exceptionType,$path){
 $s=Wait-UI "$label summary" {$e=FindId $w 'ImagePlaceholderText';if($e -and $e.Current.Name -match [regex]::Escape($summaryNeedle)){$e}}
 $text=$s.Current.Name
 if($text -notmatch [regex]::Escape($summaryNeedle) -or $text.Contains($path) -or $text -match '\\n'){throw "$label summary check failed"}
 $b=FindId $w 'ImageErrorDetailsToggle';$b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
 $d=Wait-UI "$label detail" {$e=FindId $w 'ImageErrorDetailText';try{$v=$e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value;if($v){$e}}catch{}}
 $detail=$d.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
 if($detail -notmatch [regex]::Escape($exceptionType) -or -not $detail.Contains($path)){throw "$label detail check failed"}
 (FindId $w 'ImageErrorCopyButton').GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
 $clip=Wait-UI "$label clipboard" {$v=Get-Clipboard -Raw;if($v -and $v.Contains($exceptionType)){$v}}
 if(-not $clip.Contains($exceptionType)){throw "$label clipboard check failed"}
 Write-Host "[成功] $label"
}
if(-not(Test-Path -LiteralPath $AppPath)){throw 'AppPath not found'}
$exe=(Resolve-Path $AppPath).Path;$tmp=Join-Path $env:TEMP ('MMN-ErrorUI-'+[guid]::NewGuid().ToString('N'));$bad=Join-Path $tmp 'invalid.zip';$denied=Join-Path $tmp 'denied.zip';$p=$null;$acl=$false;$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
try{
 New-Item -ItemType Directory $tmp -Force|Out-Null
 [IO.File]::WriteAllText($bad,'not a zip archive')
 $z=[IO.Compression.ZipFile]::Open($denied,[IO.Compression.ZipArchiveMode]::Create);$z.Dispose()
 $p=Start-Process $exe -WorkingDirectory (Split-Path $exe) -PassThru
 $w=Wait-UI 'main window' {$n=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty,'MangaMeeya Next');$id=New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty,$p.Id);[System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants,(New-Object System.Windows.Automation.AndCondition($n,$id)))}
 OpenFile $w $p.Id $bad
 RunCase $w 'K-08 malformed ZIP' '書庫の読み込み' 'InvalidDataException' $bad
 $toggle=FindId $w 'ImageErrorDetailsToggle';if($toggle.Current.Name -eq '詳細を隠す'){$toggle.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()}
 $acl=$true
 & icacls.exe $denied /deny "$($sid):(R)"|Out-Null;if($LASTEXITCODE -ne 0){throw 'ACL deny failed'}
 OpenFile $w $p.Id $denied
 RunCase $w 'K-09 access denied' 'アクセス権限' 'UnauthorizedAccessException' $denied
 Write-Host '[成功] K-08 / K-09 UI自動テスト完了'
}
finally{
 if($acl){& icacls.exe $denied /remove:d $sid|Out-Null}
 if($p){try{if(-not $p.HasExited){$p.CloseMainWindow()|Out-Null;if(-not $p.WaitForExit(15000)){$p.Kill();$p.WaitForExit()}}}catch{};$p.Dispose()}
 if(Test-Path $tmp){Remove-Item $tmp -Recurse -Force}
}
