# MangaMeeya v7.4b 標準INI 全件辞書（第1段階：原文インベントリ）

- 対象: ユーザー提供 `MangaMeeya v7.4b.zip` 内 `MangaMeeya v7.4b/MangaMeeya.ini`
- 文字コード: CP932（Shift_JIS系）
- 原版ファイルサイズ: 11,636 bytes
- 集計: 33セクション / 697キー
- 作成時のNext基準: `main` `3ab1e28329cb1ddc6b7984c81da135bee34a3a3e`（PR #133の変更を含む基準）。PR #133は2026-12-30にmainへMerge済み。現在のPRベースは`main`。

## 1. この段階の範囲

この文書では、標準INIの**原文全体を保存し、33セクション・697キーのインベントリを固定**する。原文値は意味・単位・列挙値・有効範囲を確定する根拠ではない。キー名から用途が想像できても、原版UIまたは実機で確認するまでは推定として扱う。

- 数値は整数表現であることのみ確認。フラグ、列挙値、単位、範囲は未確定。
- `@width` 等を含む値は式/テンプレート候補。構文、演算子、評価順は未確定。
- 空欄はINI上の空文字列。未設定・既定動作・NULLのどれかはキーごとに調査する。
- `LogFont` のような長い符号化値は不透明データとして保持し、意味を推測しない。
- **Next対応は全キー未照合**。似た名前の設定が存在するだけで実装済みとしない。

## 2. セクション別集計

| セクション | キー数 | 調査領域（候補） |
|---|---:|---|
| `Config` | 109 | 全体・ウィンドウ・表示・ページ移動・先読み/キャッシュ・スクロール・保存 |
| `Loader` | 5 | 書庫/JPEG/PDFローダー |
| `QuickSave1` | 13 | クイックセーブ1の保存形式/オプション |
| `QuickSave2` | 13 | クイックセーブ2の保存形式/オプション |
| `QuickSave3` | 13 | クイックセーブ3の保存形式/オプション |
| `QuickSave4` | 13 | クイックセーブ4の保存形式/オプション |
| `Susie` | 2 | Susieプラグイン |
| `Text` | 16 | テキスト表示 |
| `ViewWindow` | 3 | 別表示ウィンドウ |
| `ThumbNail1` | 11 | サムネイルプリセット1 |
| `ThumbNail2` | 11 | サムネイルプリセット2 |
| `ThumbNail3` | 11 | サムネイルプリセット3 |
| `ThumbNail4` | 11 | サムネイルプリセット4 |
| `ThumbNail5` | 11 | サムネイルプリセット5 |
| `Loupe` | 5 | ルーペ |
| `BG` | 4 | 背景（主表示候補） |
| `BG2` | 4 | 背景（副表示候補） |
| `FolderTree` | 5 | フォルダツリー |
| `BookList` | 7 | ブックリスト/履歴/再生 |
| `ToolBar` | 26 | ツールバーとコマンド配置 |
| `BookRack` | 6 | 本棚 |
| `BookContents` | 4 | 目次 |
| `Print` | 11 | 印刷 |
| `Find` | 10 | 検索条件 |
| `PadKeyConfig` | 0 | ゲームパッド割当（標準値なし） |
| `PadDevice_1` | 59 | ゲームパッド軸/ボタン |
| `KeyBoardKeyConfig` | 175 | コマンド1～175のキー割当 |
| `MouseKeyConfig` | 72 | 7×8マウス割当とジェスチャー |
| `CommandConfig` | 0 | コマンド追加設定（標準値なし） |
| `BookMark` | 1 | しおり履歴 |
| `Http` | 13 | HTTP/ダウンロード/認証/プロキシ |
| `AutoDisp` | 7 | 自動ページ表示・分割の判定式 |
| `AvisynthPlugin` | 46 | Avisynthとプロファイル/スクリプト |

## 3. 標準INI原文（全件）

以下は原文のキー名・値・並び順を維持した転記。原文の意味付けや値の変換は行っていない。

```ini
;マンガミーヤ v7.4

[Config]
StartUpLeft=-2147483648
StartUpTop=-2147483648
StartUpWidth=640
StartUpHeight=480
SaveWindowPosSize=1
SaveWindowRectLeft=26
SaveWindowRectRight=682
SaveWindowRectTop=58
SaveWindowRectBottom=617
SaveWindowMaximize=0
FullScreen=0
Exclusive=0
PageMode=1
ScaleMode=0
ScaleModeOption=0
FilpScaleMode=1
Centering=0
OriginRetain=0
AutoRead=1
PreFilter=0
BundleLoad=0
ScaleFilter=4
PageTrackBar=1
Overlay=0
PageEffect=0
FlipWait=20
CaptionText=0
DispTextInfo=1
DispSeek=0
MouseHook=1
LoadOption=1
NoFileOp=0
HideCursor=0
TopMost=0
WorkArea=0
AutoUpdate=0
SmoothScroll=1
PreventScreenMonitorSave=0
PopupPane=1
PopupMenu=1
PopupTool=1
UrlDialogOpen=0
EditFileDelete=1
StartupOpen=0
NoConfirmDeleteList=0
ExprogramExe=
ExprogramParam="<FILEPATH>"
PrepageForwardNum=1
PrepageBackwardNum=1
PrepageThreadPriority=2
PrepageFileCacheRate=75
GCLimitSize=0
CacheNum=6
FileCacheSize=0
ResizeCache=0
DScale=150
PDFLoadScale=3
PDFOptionalScale=100
OptionalScale=100
OptionalWidth=0
OptionalHeight=0
OptionalLoad=0
SubFolder=0
Begin=0
Distance1=1
Distance2=5
Distance3=30
Distance4=4
MoveCheckSize=0
LeftDragScrollSpeed=1
RightDragScrollSpeed=4
ScrollUnit=0
KeyBoardHScrollSpeed=100
KeyBoardVScrollSpeed=100
MouseWheelHScrollSpeed=25
MouseWheelVScrollSpeed=25
SmoothScrollSpeed=0
SmoothScrollAccel=50000
ScrollOrder=0
ScrollSpool=0
Origin=1
DoorPage=0
FirstHalfInsert=0
AutoPageChange=0
Auto1Page=0
DispScrollBar=1
Sort=1
FolderSort=0
CurrentFolder=
SaveFolder=
InitialBrowseFolder=
SaveFilterIndex=0
SaveJpgQuality=75
SaveJpgSampling=0
SaveJpgProgressive=0
SaveJpgExif=1
SavePngCompress=9
SaveJp2Ratio=5
SaveJp2Wlev=5
SaveJp2Dquant=0
SaveJp2Wt=0
SaveJp2Mct=1
SaveZip=0
SaveZipCompress=7
SaveZipStore=0
SaveZipAddList=0
SaveOriginal=0
FSChangeDisplayMode=0
FSDisplayMode=0

[Loader]
ArcNoncache=0
ArcAtonce=0
JpegYCbCr=0
JpegForceGray=0
PdfType=0

[QuickSave1]
Format=0
Folder=
Option=0
JpgQuality=75
JpgSampling=0
JpgProgressive=0
JpgExif=1
PngCompress=9
Jp2Ratio=5
Jp2Wlev=5
Jp2Dquant=0
Jp2Wt=0
Jp2Mct=1

[QuickSave2]
Format=0
Folder=
Option=0
JpgQuality=75
JpgSampling=0
JpgProgressive=0
JpgExif=1
PngCompress=9
Jp2Ratio=5
Jp2Wlev=5
Jp2Dquant=0
Jp2Wt=0
Jp2Mct=1

[QuickSave3]
Format=0
Folder=
Option=0
JpgQuality=75
JpgSampling=0
JpgProgressive=0
JpgExif=1
PngCompress=9
Jp2Ratio=5
Jp2Wlev=5
Jp2Dquant=0
Jp2Wt=0
Jp2Mct=1

[QuickSave4]
Format=0
Folder=
Option=0
JpgQuality=75
JpgSampling=0
JpgProgressive=0
JpgExif=1
PngCompress=9
Jp2Ratio=5
Jp2Wlev=5
Jp2Dquant=0
Jp2Wt=0
Jp2Mct=1

[Susie]
Enable=1
PluginPath=SusiePlugin

[Text]
Dir=0
CharWidth=0
CharHeight=14
WrapCharNum=0
TabCharNum=4
LineSpace=0
UpSpace=10
DownSpace=10
LeftSpace=10
RightSpace=10
Ruby=0
RubySize=50
TextColor=0
BGColor=16777215
Charset=0
LogFont=8P///wAAAAAAAAAAAAAAAJABAAAAAACAAAAAAYJsgnIgg1ODVoNig04AAAAAAAAAAAAAAAAAAAAAAAAA

[ViewWindow]
MaxNum=1
Open=0
Type=0

[ThumbNail1]
Filter=0
Load=1
Origin=0
Column=8
Width=48
Height=48
RowSpace=0
ColumnSpace=0
Save=0
Name=0
SaveFolder=

[ThumbNail2]
Filter=0
Load=0
Origin=0
Column=16
Width=64
Height=96
RowSpace=0
ColumnSpace=0
Save=0
Name=0
SaveFolder=

[ThumbNail3]
Filter=0
Load=1
Origin=0
Column=0
Width=64
Height=64
RowSpace=0
ColumnSpace=0
Save=0
Name=1
SaveFolder=

[ThumbNail4]
Filter=0
Load=0
Origin=0
Column=0
Width=128
Height=128
RowSpace=0
ColumnSpace=0
Save=0
Name=2
SaveFolder=

[ThumbNail5]
Filter=0
Load=0
Origin=0
Column=20
Width=42
Height=250
RowSpace=35
ColumnSpace=0
Save=0
Name=0
SaveFolder=

[Loupe]
Radius=4
Scale=2
Frame=1
PreventPop=0
KeepWithin=0

[BG]
Type=0
Color=8421504
WallPaperPath=
WallPaperType=0

[BG2]
Type=0
Color=8421504
WallPaperPath=
WallPaperType=0

[FolderTree]
Disp=0
FixRoot=0
SplitPos=200
SplitPos2=200
RootPath=

[BookList]
Disp=0
SaveHistory=1
PlayListLoop=0
SplitPos=200
PlayInterval=1000
PlayDispTime=1
PlayScroll=0

[ToolBar]
TrackBar=1
ButtonType=0
LeftButtonNum=12
RightButtonNum=10
Button1=73
Button2=0
Button3=75
Button4=4
Button5=110
Button6=3
Button7=74
Button8=0
Button9=64
Button10=0
Button11=0
Button12=12
Button13=11
Button14=109
Button15=0
Button16=0
Button17=29
Button18=35
Button19=0
Button20=78
Button21=0
Button22=23

[BookRack]
Disp=0
SplitPos=200
ShadowWidth=0
ShadowHeight=0
Arc=50
LightDir=-10

[BookContents]
Disp=0
SplitPos=200
Page=0
Index=0

[Print]
MarginLeft=0
MarginTop=0
MarginRight=0
MarginBottom=0
Row=1
Column=1
Order1=0
Order2=1
OutOrder=0
DevNames=
DevMode=

[Find]
Name=
WidthAbove=0
WidthBelow=0
HeightAbove=0
HeightBelow=0
SizeAbove=0
SizeBelow=0
TimeAbove=1601/1/1/0/0/0
TimeBelow=1601/1/1/0/0/0
LoadFilter=0

[PadKeyConfig]

[PadDevice_1]
GUID=
Invalid=1
InactiveInvalid=1
ScrollSpeed=5
CursorSpeed=5
ZoomSpeed=5
Allowance=5
X_Y=1
Z_RZ=2
RX_RY=3
POV=4
Button1=2
Button2=1
Button3=20
Button4=21
Button5=1024
Button6=1029
Button7=35
Button8=140
Button9=0
Button10=0
Button11=0
Button12=0
Button13=0
Button14=0
Button15=0
Button16=0
Button17=0
Button18=0
Button19=0
Button20=0
Button21=0
Button22=0
Button23=0
Button24=0
Button25=23
Button26=73
Button27=44
Button28=45
Button29=0
Button30=15
Button31=25
Button32=26
Button33=0
Button34=0
Button35=0
Button36=0
Button37=0
Button38=0
Button39=0
Button40=0
Button41=8
Button42=7
Button43=4
Button44=3
Button45=0
Button46=0
Button47=0
Button48=0

[KeyBoardKeyConfig]
CMD1=39
CMD2=37
CMD3=296
CMD4=294
CMD5=34
CMD6=33
CMD7=1063
CMD8=1061
CMD9=295
CMD10=293
CMD11=35
CMD12=36
CMD13=590
CMD14=581
CMD15=32
CMD16=40
CMD17=38
CMD18=38
CMD19=40
CMD20=107
CMD21=109
CMD22=13
CMD23=1037
CMD24=86
CMD25=90
CMD26=88
CMD27=67
CMD28=66
CMD29=76
CMD30=551
CMD31=549
CMD32=550
CMD33=552
CMD34=65
CMD35=72
CMD36=13
CMD37=27
CMD38=37
CMD39=38
CMD40=39
CMD41=40
CMD42=70
CMD43=71
CMD44=49
CMD45=50
CMD46=51
CMD47=52
CMD48=53
CMD49=54
CMD50=55
CMD51=56
CMD52=57
CMD53=48
CMD54=0
CMD55=0
CMD56=0
CMD57=0
CMD58=0
CMD59=0
CMD60=0
CMD61=0
CMD62=0
CMD63=226
CMD64=591
CMD65=595
CMD66=598
CMD67=579
CMD68=592
CMD69=597
CMD70=1139
CMD71=585
CMD72=78
CMD73=596
CMD74=551
CMD75=549
CMD76=807
CMD77=805
CMD78=578
CMD79=589
CMD80=700
CMD81=582
CMD82=0
CMD83=220
CMD84=368
CMD85=369
CMD86=370
CMD87=371
CMD88=372
CMD89=373
CMD90=374
CMD91=375
CMD92=376
CMD93=377
CMD94=112
CMD95=113
CMD96=114
CMD97=115
CMD98=116
CMD99=117
CMD100=118
CMD101=119
CMD102=120
CMD103=121
CMD104=0
CMD105=0
CMD106=0
CMD107=0
CMD108=0
CMD109=0
CMD110=0
CMD111=0
CMD112=0
CMD113=0
CMD114=0
CMD115=0
CMD116=0
CMD117=0
CMD118=0
CMD119=0
CMD120=0
CMD121=0
CMD122=0
CMD123=0
CMD124=0
CMD125=0
CMD126=0
CMD127=0
CMD128=0
CMD129=0
CMD130=0
CMD131=0
CMD132=0
CMD133=0
CMD134=0
CMD135=0
CMD136=0
CMD137=0
CMD138=0
CMD139=0
CMD140=0
CMD141=0
CMD142=0
CMD143=0
CMD144=0
CMD145=0
CMD146=0
CMD147=0
CMD148=0
CMD149=0
CMD150=0
CMD151=0
CMD152=0
CMD153=0
CMD154=0
CMD155=0
CMD156=0
CMD157=0
CMD158=0
CMD159=0
CMD160=0
CMD161=0
CMD162=0
CMD163=0
CMD164=0
CMD165=0
CMD166=0
CMD167=0
CMD168=0
CMD169=0
CMD170=0
CMD171=0
CMD172=0
CMD173=0
CMD174=0
CMD175=0

[MouseKeyConfig]
Button_1_1=1
Button_1_2=0
Button_1_3=512
Button_1_4=0
Button_1_5=0
Button_1_6=0
Button_1_7=0
Button_1_8=0
Button_2_1=2
Button_2_2=0
Button_2_3=515
Button_2_4=0
Button_2_5=0
Button_2_6=0
Button_2_7=0
Button_2_8=0
Button_3_1=17
Button_3_2=15
Button_3_3=20
Button_3_4=0
Button_3_5=0
Button_3_6=0
Button_3_7=0
Button_3_8=0
Button_4_1=19
Button_4_2=0
Button_4_3=21
Button_4_4=0
Button_4_5=0
Button_4_6=0
Button_4_7=0
Button_4_8=0
Button_5_1=29
Button_5_2=0
Button_5_3=514
Button_5_4=516
Button_5_5=0
Button_5_6=773
Button_5_7=0
Button_5_8=0
Button_6_1=0
Button_6_2=0
Button_6_3=0
Button_6_4=0
Button_6_5=0
Button_6_6=0
Button_6_7=0
Button_6_8=0
Button_7_1=0
Button_7_2=0
Button_7_3=0
Button_7_4=0
Button_7_5=0
Button_7_6=0
Button_7_7=0
Button_7_8=0
DblClickInterval=500
DblClickWait=0
DragAllowance=4
LongPush=1000
LongPushInterval=500
Gesture_1=200727
Gesture_2=69658
Gesture_3=4210
Gesture_4=73874
Gesture_5=8199
Gesture_6=663560
GestureIgnoreSame=0
GestureUnitLength=30
GestureSplitTime=200
GestureThreshold1=60
GestureThreshold2=90

[CommandConfig]

[BookMark]
MaxHistorySize=5

[Http]
MaxConnectNum=1
LimitContentLength=16
BufferSize=4096
MaxRetryNum=0
DownFolder=
RefererType=0
Referer=
AuthorizationType=0
Authorization=
ProxyType=0
Proxy=
UserAgent=
LinkTag=15

[AutoDisp]
TwoPage=@height>@width
HalfPageV=@width>@height
HalfPageVPos=@width/2
HalfPageVAllowance=0
HalfPageH=@height>@width
HalfPageHPos=@height/2
HalfPageHAllowance=0

[AvisynthPlugin]
AvisynthPluginPath=AvisynthPlugin
DefaultProfile=1
AvisynthFilter=0
AvisynthFilterKeep=0
ProfileName1=1:漫画用(強めの2Dノイズ除去+シャープネス)
Script1=YUY2へ変換().KenKunNR(256,3,50).WarpSharp(64,,64)
ProfileName2=2:汎用(軽めの2Dノイズ除去)
Script2=YUY2へ変換()._2DCleanYUY2(0,8,2,2,0,6,6)
ProfileName3=3:ウェーブレットノイズ除去
Script3=YUY2へ変換().waveletReducer()
ProfileName4=4:色調補正(明るく)
Script4=YUY2へ変換().ColorYUY2(50.000000,,50.000000)
ProfileName5=5:色調補正(暗く)
Script5=YUY2へ変換().ColorYUY2(-41.234501)
ProfileName6=6:回転(右90度)
Script6=回転(false,true,false,false,false,false)
ProfileName7=7:回転(180度)
Script7=回転(false,false,true,false,false,false)
ProfileName8=8:回転(左90度)
Script8=回転(false,false,false,true,false,false)
ProfileName9=9:シャープ
Script9=YUY2へ変換().UnsharpMask()
ProfileName10=10:ぼかし
Script10=YUY2へ変換().KenKunNR(,,100)
ProfileName11=11:線を細く
Script11=YUY2へ変換().WarpSharp(,,255)
ProfileName12=12:線を太く
Script12=YUY2へ変換().WarpSharp(-256)
ProfileName13=13:油絵調
Script13=YUY2へ変換().KenKunNR(256,,60).WarpSharp(,,,-10.000000)
ProfileName14=14:クリッピング
Script14=クリッピング((@width*0.06)&0xFFFE,(@height*0.06)&0xFFFE,@width*0.06,@height*0.06,true,2,2,false,true)
ProfileName15=15:縦横どちらかあわせる
Script15=リサイズ((((@wndwidth*@height>=@wndheight*@width)*((@wndwidth-16.0)/@width)+(@wndwidth*@height<=@wndheight*@width)*((@wndheight-16.0)/@height))*@width)&0xfffe,(((@wndwidth*@height>@wndheight*@width)*((@wndwidth-16.0)/@width)+(@wndwidth*@height<@wndheight*@width)*((@wndheight-16.0)/@height))*@height)&0xfffe)
ProfileName16=16:ウインドウサイズにあわせる(2ページ用)
Script16=リサイズ((((@wndwidth/2*@height>=@wndheight*@width)*((@wndheight-0.0)/@height)+(@wndwidth/2*@height<=@wndheight*@width)*((@wndwidth/2-0.0)/@width))*@width)&0xfffe,(((@wndwidth/2*@height>@wndheight*@width)*((@wndheight-0.0)/@height)+(@wndwidth/2*@height<@wndheight*@width)*((@wndwidth/2-0.0)/@width))*@height)&0xfffe)
ProfileName17=17:画像情報表示
Script17=RGB32へ変換().テキスト表示(0,0,"@name\n@widthx@height\n@size [Byte]",0xffffff,0,0x000001,true,"ＭＳ ゴシック",24)
ProfileName18=18:ページ番号表示
Script18=RGB32へ変換().テキスト表示(@width-8-((@page>=1000)*8+(@page>=100)*8+(@page>=10)*8+8+(@totalpage>=1000)*8+(@totalpage>=100)*8+(@totalpage>=10)*8+8),@height-16,"@page/@totalpage",0xffff00,0,0x000001,true,"ＭＳ ゴシック",16)
ProfileName19=19:4枚表示
Script19=RGB24へ変換().複数枚表示(0,@wndheight,"0 1\n2 3",@page)
ProfileName20=20:
Script20=
ProfileName21=ファイル個別プロファイル
Script21=
```

## 4. 集計・整合性検査

- セクション数: 33。
- キー数: 697。
- セクション内の重複キー: 0件。
- 同名セクションの再出現: 0件。
- 0キーのセクション: `PadKeyConfig`、`CommandConfig`（セクション自体は原文に存在）。
- `KeyBoardKeyConfig`: `CMD1`～`CMD175` の175キー。
- `MouseKeyConfig`: `Button_1_1`～`Button_7_8` の56キーと、クリック/ドラッグ/長押し/ジェスチャー関連16キー。
- `ToolBar`: 26キー。左右ボタン数は12/10、`Button1`～`Button22`を含む。
- `AvisynthPlugin`: 46キー。設定、プロファイル名、スクリプトを含む。

## 5. 意味・値域の確定に関する注意

特に次の領域は、標準値だけでは仕様を確定できない。

1. `Config`: ページ/スケールモードの列挙値、先読み・キャッシュの単位と上限、スクロール速度と優先順位、保存形式オプション。
2. `KeyBoardKeyConfig.CMDn`: キーコード、修飾キー、特殊キーの符号化規則。
3. `MouseKeyConfig`: 7×8スロットのイベント対応、複合入力、ジェスチャー値の符号化規則。
4. `PadDevice_1`: 軸・ボタン番号・入力コード。
5. `AutoDisp`: 式言語、評価順、境界値、分割位置の単位。
6. `AvisynthPlugin.ScriptN`: 実行環境、利用可能関数、失敗時の挙動。
7. `QuickSave1`～`4` / `ThumbNail1`～`5`: UI上のプリセット選択との対応。

## 6. 次の調査段階

この原文インベントリを基準に、キー単位で「意味」「型/単位」「値域/列挙値」「関連キー」「原版UIの設定場所」「Nextの対応先」「根拠」「確度」を追記する。優先順は `Config`、入力系、`ToolBar`、`AutoDisp`、先読み/キャッシュ、サムネイル、作品管理、保存/印刷/検索、Avisynth/HTTP。

実装状態は「UI実装済み」「基盤実装済み」「アプリ統合済み」「自動検証済み」「Windows実機確認済み」を分ける。原版との意味的な一致が未確認なら、Nextに似た設定があっても「未照合」または「部分対応」に留める。
