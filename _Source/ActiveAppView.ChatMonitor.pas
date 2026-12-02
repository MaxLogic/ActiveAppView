unit ActiveAppView.ChatMonitor;

interface

uses
  Winapi.Windows, System.Character, System.Classes, System.Generics.Collections, System.IniFiles,
  System.SyncObjs, System.SysUtils,
  MaxLogic.Cache,
  ActiveAppView.ConfigCache;

function RunChatMonitorSelfTests(const aArg: string): Integer;

type
  TChatAppSnapshot = record
    Wnd: hWnd;
    Caption: string;
  end;

  IChatAppMetadata = interface(IInterface)
    ['{AC67D233-026B-49A9-9828-6508E7C478E1}']
    function GetAppUserModelID: string;
    function GetCommandLineParams: string;
    function GetFileName: string;
    property AppUserModelID: string read GetAppUserModelID;
    property CommandLineParams: string read GetCommandLineParams;
    property FileName: string read GetFileName;
  end;

  TChatMonitor = class
  private
    type
      TMonitoredAppState = record
        HasUnreadMessages: Boolean;
        IsPwa: Boolean;
        LastSoundPlayed: TDateTime;
      end;
  private
    fBeeperDatabasePath: string;
    fBeeperUnreadChecker: TFunc<Boolean>;
    fCancel: TEvent;
    fConfigCache: TConfigCache;
    fEnabled: Boolean;
    fMetadataCache: IMaxCache;
    fMetadataResolver: TFunc<hWnd, IChatAppMetadata>;
    fMonitoredApps: TDictionary<hWnd, TMonitoredAppState>;
    fOwnConfigCache: Boolean;
    fPwaClosedSound: string;
    fReviewMaskFileName: string;
    fSoundEnabled: Boolean;
    fSoundThrottling: TDictionary<string, TDateTime>;
    fUnreadMessageSound: string;
    fUnreadMessageSoundInterval: Integer;
    fWpnBadgeLoader: TFunc<TDictionary<string, Boolean>, Boolean>;
    fWpnDatabasePath: string;

    class function AnyRuleNeedsMetadata(const aRules: TReviewRuleArray): Boolean; static;
    class function BuildMetadataCacheKey(const aWnd: hWnd; const aPid: Cardinal;
      const aStartedAt: Int64): string; static;
    class function ShouldReloadIncompleteMetadata(const aComplete: Boolean;
      const aLoadedAt, aNow: UInt64): Boolean; static;
    class function HasUnreadMessageCountInCaption(const aCaption: string): Boolean; static;
    class function IsUnreadCounterDigit(aChar: Char; out aIsNonZeroDigit: Boolean): Boolean; static;
    class function IsUnreadCounterPaddingChar(aChar: Char): Boolean; static;
    class function IsUnreadCounterStartChar(aChar: Char): Boolean; static;
    class function IsUnreadCounterTerminatorChar(aChar: Char): Boolean; static;
    class function ParseCommandLineParams(const aCommandLine: string): string; static;
    function GetMetadataCached(const aWnd: hWnd): IChatAppMetadata;
    function HasUnreadMessagesForApp(
      const aCaption: string;
      const aMetadata: IChatAppMetadata;
      var aWpnBadgesLoaded: Boolean;
      aWpnBadges: TDictionary<string, Boolean>;
      var aBeeperChecked: Boolean;
      var aBeeperHasUnread: Boolean): Boolean;
    procedure LoadConfiguration(aIni: TMemIniFile);
    function MatchesReviewRule(
      const aAppCaption: string;
      const aMetadata: IChatAppMetadata;
      const aRule: TReviewRule): Boolean;
    function MatchesReviewExcludeRule(
      const aAppCaption: string;
      const aMetadata: IChatAppMetadata;
      const aRule: TReviewRule): Boolean;
    function PlaySoundFile(const aFileName: string; const aThrottleSeconds: Integer = 5): Boolean;
    class function ShouldPrefetchMetadataInParallel: Boolean; static;
    function PrefetchMetadataInParallel(
      const aApps: TArray<TChatAppSnapshot>): TArray<IChatAppMetadata>;
    function ResolveMetadata(const aWnd: hWnd): IChatAppMetadata;
    procedure SetSoundEnabled(const aValue: Boolean);
    function ShouldReviewApp(
      const aAppCaption: string;
      const aMetadata: IChatAppMetadata;
      const aRules: TReviewRuleArray): Boolean;
  public
    constructor Create(aSettings: TMemIniFile);
    destructor Destroy; override;

    function GetUnreadWindows: TArray<HWND>;
    procedure Process;
    procedure ProcessSnapshot(const aApps: TArray<TChatAppSnapshot>);
    procedure RequestStop;
    procedure UseConfigCache(aConfigCache: TConfigCache);
    property SoundEnabled: Boolean read fSoundEnabled write SetSoundEnabled;
  end;

implementation

uses
  System.DateUtils, System.IOUtils, System.JSON, System.StrUtils,
  Winapi.MMSystem,
  AutoFree, maxLogic.StrUtils, maxLogic.Windows.Desktop, MaxLogic.Windows.Identity,
  ActiveAppView.UnreadSources, ActiveAppView.WindowSnapshots, ActiveAppViewCore;

type
  // Lets the monitor retry a lookup whose helper process failed without discarding what it did learn.
  IChatAppMetadataLoadState = interface(IInterface)
    ['{B381BA83-2C96-4F1E-8249-99FB48692FB2}']
    function GetComplete: Boolean;
    function GetLoadedAt: UInt64;
  end;

  TChatAppMetadata = class(TInterfacedObject, IChatAppMetadata, IChatAppMetadataLoadState)
  private
    fAppUserModelID: string;
    fCommandLineParams: string;
    fComplete: Boolean;
    fFileName: string;
    fLoadedAt: UInt64;
  public
    constructor Create(
      const aFileName: string;
      const aAppUserModelID: string;
      const aCommandLineParams: string); overload;
    constructor Create(
      const aFileName: string;
      const aAppUserModelID: string;
      const aCommandLineParams: string;
      const aComplete: Boolean); overload;
    function GetAppUserModelID: string;
    function GetCommandLineParams: string;
    function GetComplete: Boolean;
    function GetFileName: string;
    function GetLoadedAt: UInt64;
  end;

const
  cCommandLineParamsSelfTestArg = '--self-test-chat-monitor-command-line-params';
  cExternalUnreadSelfTestArg = '--self-test-chat-monitor-external-unread';
  cMetadataCacheNamespace = 'activeappview.chat-monitor.metadata';
  cMetadataCachePolicySelfTestArg = '--self-test-chat-monitor-metadata-cache-policy';
  // Window metadata cannot change while the window's process lives, so entries stay until the window is
  // gone. A window that is no longer enumerated stops touching its entry and is swept after this idle time.
  cMetadataIdleMs = 5 * 60 * 1000;
  cMetadataIncompleteRetryMs = 2 * 60 * 1000;
  cMetadataSweepIntervalMs = 60 * 1000;
  cReviewRuleConjunctionSelfTestArg = '--self-test-chat-monitor-review-rule-conjunction';
  cSoundFallbackSelfTestArg = '--self-test-chat-monitor-sound-fallback';
  cSoundIntervalRespectedSelfTestArg = '--self-test-chat-monitor-sound-interval-respected';
  cSoundThrottleFailureRetrySelfTestArg = '--self-test-chat-monitor-sound-throttle-failure-retry';
  cSoundToggleThrottleSelfTestArg = '--self-test-chat-monitor-sound-toggle-throttle';
  cMetadataPrefetchPolicySelfTestArg = '--self-test-chat-monitor-metadata-prefetch-policy';
  cUnreadCaptionSelfTestArg = '--self-test-chat-monitor-unread-caption';

type
  TPlaySoundProc = function(aSoundName: PChar; aModule: HMODULE; aFlags: DWORD): BOOL; stdcall;
  TMessageBeepProc = function(aType: UINT): BOOL; stdcall;

var
  gPlaySoundProc: TPlaySoundProc = Winapi.MMSystem.PlaySound;
  gMessageBeepProc: TMessageBeepProc = Winapi.Windows.MessageBeep;
  gSelfTestMessageBeepCount: Integer = 0;

function SelfTestMessageBeep(aType: UINT): BOOL; stdcall;
begin
  Inc(gSelfTestMessageBeepCount);
  Result := True;
end;

function SelfTestMessageBeepFail(aType: UINT): BOOL; stdcall;
begin
  Inc(gSelfTestMessageBeepCount);
  Result := False;
end;

function BoolToText(aValue: Boolean): string;
begin
  if aValue then
    Result := 'true'
  else
    Result := 'false';
end;

function CheckUnreadCaptionCase(const aCaseName: string; const aCaption: string;
  aExpected: Boolean): string;
var
  lActual: Boolean;
begin
  lActual := TChatMonitor.HasUnreadMessageCountInCaption(aCaption);
  if lActual = aExpected then
    Exit('');

  Result := Format('SELFTEST FAILED: %s expected=%s actual=%s caption="%s"',
    [aCaseName, BoolToText(aExpected), BoolToText(lActual), aCaption]);
end;

function CheckCommandLineParamsCase(
  const aCaseName: string;
  const aCommandLine: string;
  const aExpectedParams: string): string;
var
  lActualParams: string;
begin
  lActualParams := TChatMonitor.ParseCommandLineParams(aCommandLine);
  if lActualParams = aExpectedParams then
    Exit('');

  Result := Format(
    'SELFTEST FAILED: %s expected="%s" actual="%s" commandLine="%s"',
    [aCaseName, aExpectedParams, lActualParams, aCommandLine]);
end;

function RunCommandLineParamsSelfTest: Integer;
var
  lFailure: string;
begin
  Result := 0;

  lFailure := CheckCommandLineParamsCase(
    'quoted-space-delimiter',
    '"C:\Tools\tool.exe" --profile prod',
    '--profile prod');
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckCommandLineParamsCase(
    'unquoted-tab-delimiter',
    'C:\Tools\tool.exe'#9'--profile prod',
    '--profile prod');
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckCommandLineParamsCase(
    'no-params',
    'C:\Tools\tool.exe',
    '');
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;
end;

function RunUnreadCaptionSelfTest: Integer;
var
  lFailure: string;
begin
  Result := 0;

  lFailure := CheckUnreadCaptionCase('classic-parentheses', 'Teams (1)', True);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('broken-closing-parenthesis', 'Teams (1(', False);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('bidi-marks-padding',
    'Teams (' + #$200E + '12' + #$200F + ')', True);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('fullwidth-parentheses',
    'Teams ' + #$FF08 + '3' + #$FF09, True);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('fullwidth-digits',
    'Teams ' + #$FF08 + #$FF13 + #$FF09, True);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('devanagari-digits',
    'Teams (' + #$0969 + ')', True);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('zero-count', 'Teams (0)', False);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('empty-parentheses', 'Teams ()', False);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;

  lFailure := CheckUnreadCaptionCase('non-digit-content', 'Teams (abc)', False);
  if lFailure <> '' then
  begin
    Writeln(lFailure);
    Exit(1);
  end;
end;

function RunSoundFallbackSelfTest: Integer;
var
  lIniFile: TMemIniFile;
  lMissingSoundFileName: string;
  lMonitor: TChatMonitor;
  lOriginalMessageBeepProc: TMessageBeepProc;
  lSettingsFileName: string;
begin
  Result := 0;
  lMissingSoundFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.missing.wav');
  lSettingsFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound.ini');
  if TFile.Exists(lMissingSoundFileName) then
    TFile.Delete(lMissingSoundFileName);

  lIniFile := TMemIniFile.Create(lSettingsFileName, TEncoding.UTF8, False);
  try
    lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
    lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', True);
    lIniFile.UpdateFile;

    lMonitor := TChatMonitor.Create(lIniFile);
    try
      lOriginalMessageBeepProc := gMessageBeepProc;
      gSelfTestMessageBeepCount := 0;
      gMessageBeepProc := SelfTestMessageBeep;
      try
        lMonitor.PlaySoundFile(lMissingSoundFileName);
      finally
        gMessageBeepProc := lOriginalMessageBeepProc;
      end;
    finally
      lMonitor.Free;
    end;
  finally
    lIniFile.Free;
    if TFile.Exists(lSettingsFileName) then
      TFile.Delete(lSettingsFileName);
  end;

  if gSelfTestMessageBeepCount <> 1 then
  begin
    Writeln(Format('SELFTEST FAILED: fallback beep expected=1 actual=%d', [gSelfTestMessageBeepCount]));
    Result := 1;
  end;
end;

function RunSoundToggleThrottleSelfTest: Integer;
var
  lApps: TArray<TChatAppSnapshot>;
  lIniFile: TMemIniFile;
  lMaskFileName: string;
  lMissingSoundFileName: string;
  lMonitor: TChatMonitor;
  lOriginalMessageBeepProc: TMessageBeepProc;
  lSettingsFileName: string;
begin
  Result := 0;
  lMaskFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound-toggle-mask.txt');
  lMissingSoundFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.toggle-missing.wav');
  lSettingsFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound-toggle.ini');
  TFile.WriteAllText(lMaskFileName, 'caption=*Teams*', TEncoding.UTF8);
  if TFile.Exists(lMissingSoundFileName) then
    TFile.Delete(lMissingSoundFileName);

  lIniFile := TMemIniFile.Create(lSettingsFileName, TEncoding.UTF8, False);
  try
    lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
    lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', False);
    lIniFile.WriteString('ChatMonitor', 'ReviewMaskFile', lMaskFileName);
    lIniFile.WriteString('ChatMonitor', 'UnreadMessageSound', lMissingSoundFileName);
    lIniFile.WriteInteger('ChatMonitor', 'UnreadMessageSoundIntervalSeconds', 30);
    lIniFile.UpdateFile;

    lMonitor := TChatMonitor.Create(lIniFile);
    try
      SetLength(lApps, 1);
      lApps[0].Wnd := HWND(1);
      lApps[0].Caption := 'Teams (3)';

      lOriginalMessageBeepProc := gMessageBeepProc;
      gSelfTestMessageBeepCount := 0;
      gMessageBeepProc := SelfTestMessageBeep;
      try
        lMonitor.ProcessSnapshot(lApps);
        lMonitor.SoundEnabled := True;
        lMonitor.ProcessSnapshot(lApps);
      finally
        gMessageBeepProc := lOriginalMessageBeepProc;
      end;
    finally
      lMonitor.Free;
    end;
  finally
    lIniFile.Free;
    if TFile.Exists(lMaskFileName) then
      TFile.Delete(lMaskFileName);
    if TFile.Exists(lSettingsFileName) then
      TFile.Delete(lSettingsFileName);
  end;

  if gSelfTestMessageBeepCount <> 1 then
  begin
    Writeln(Format('SELFTEST FAILED: sound toggle expected=1 actual=%d', [gSelfTestMessageBeepCount]));
    Result := 1;
  end;
end;

function RunSoundThrottleFailureRetrySelfTest: Integer;
var
  lIniFile: TMemIniFile;
  lMissingSoundFileName: string;
  lMonitor: TChatMonitor;
  lOriginalMessageBeepProc: TMessageBeepProc;
  lSettingsFileName: string;
begin
  Result := 0;
  lMissingSoundFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.throttle-failure.wav');
  lSettingsFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.throttle-failure.ini');
  if TFile.Exists(lMissingSoundFileName) then
    TFile.Delete(lMissingSoundFileName);

  lIniFile := TMemIniFile.Create(lSettingsFileName, TEncoding.UTF8, False);
  try
    lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
    lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', True);
    lIniFile.UpdateFile;

    lMonitor := TChatMonitor.Create(lIniFile);
    try
      lOriginalMessageBeepProc := gMessageBeepProc;
      gSelfTestMessageBeepCount := 0;
      gMessageBeepProc := SelfTestMessageBeepFail;
      try
        lMonitor.PlaySoundFile(lMissingSoundFileName);
        lMonitor.PlaySoundFile(lMissingSoundFileName);
      finally
        gMessageBeepProc := lOriginalMessageBeepProc;
      end;
    finally
      lMonitor.Free;
    end;
  finally
    lIniFile.Free;
    if TFile.Exists(lSettingsFileName) then
      TFile.Delete(lSettingsFileName);
  end;

  if gSelfTestMessageBeepCount <> 2 then
  begin
    Writeln(Format('SELFTEST FAILED: throttle failure retry expected=2 actual=%d', [gSelfTestMessageBeepCount]));
    Result := 1;
  end;
end;

function RunSoundIntervalRespectedSelfTest: Integer;
var
  lApps: TArray<TChatAppSnapshot>;
  lIniFile: TMemIniFile;
  lMaskFileName: string;
  lMissingSoundFileName: string;
  lMonitor: TChatMonitor;
  lOriginalMessageBeepProc: TMessageBeepProc;
  lSettingsFileName: string;
begin
  Result := 0;
  lMaskFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound-interval-mask.txt');
  lMissingSoundFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound-interval-missing.wav');
  lSettingsFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.sound-interval.ini');
  TFile.WriteAllText(lMaskFileName, 'caption=*Teams*', TEncoding.UTF8);
  if TFile.Exists(lMissingSoundFileName) then
    TFile.Delete(lMissingSoundFileName);

  lIniFile := TMemIniFile.Create(lSettingsFileName, TEncoding.UTF8, False);
  try
    lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
    lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', True);
    lIniFile.WriteString('ChatMonitor', 'ReviewMaskFile', lMaskFileName);
    lIniFile.WriteString('ChatMonitor', 'UnreadMessageSound', lMissingSoundFileName);
    lIniFile.WriteInteger('ChatMonitor', 'UnreadMessageSoundIntervalSeconds', 1);
    lIniFile.UpdateFile;

    lMonitor := TChatMonitor.Create(lIniFile);
    try
      SetLength(lApps, 1);
      lApps[0].Wnd := HWND(1);
      lApps[0].Caption := 'Teams (3)';

      lOriginalMessageBeepProc := gMessageBeepProc;
      gSelfTestMessageBeepCount := 0;
      gMessageBeepProc := SelfTestMessageBeep;
      try
        lMonitor.ProcessSnapshot(lApps);
        Sleep(2200);
        lMonitor.ProcessSnapshot(lApps);
      finally
        gMessageBeepProc := lOriginalMessageBeepProc;
      end;
    finally
      lMonitor.Free;
    end;
  finally
    lIniFile.Free;
    if TFile.Exists(lMaskFileName) then
      TFile.Delete(lMaskFileName);
    if TFile.Exists(lSettingsFileName) then
      TFile.Delete(lSettingsFileName);
  end;

  if gSelfTestMessageBeepCount <> 2 then
  begin
    Writeln(Format('SELFTEST FAILED: sound interval expected=2 actual=%d', [gSelfTestMessageBeepCount]));
    Result := 1;
  end;
end;

function RunReviewRuleConjunctionSelfTest: Integer;
var
  lIniFile: TMemIniFile;
  lMetadata: IChatAppMetadata;
  lMonitor: TChatMonitor;
  lRule: TReviewRule;
  lRules: TReviewRuleArray;
  lSettingsFileName: string;
begin
  Result := 0;
  lSettingsFileName := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.selftest.review-rule.ini');
  lIniFile := TMemIniFile.Create(lSettingsFileName, TEncoding.UTF8, False);
  try
    lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
    lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', False);
    lIniFile.UpdateFile;

    lMonitor := TChatMonitor.Create(lIniFile);
    try
      SetLength(lRules, 1);
      lRule := Default(TReviewRule);
      lRule.FileNameMask := '*msedge.exe';
      lRule.CmdParamsMask := '*teams*';
      lRules[0] := lRule;

      lMetadata := TChatAppMetadata.Create(
        'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
        '',
        '--profile-directory=Default');
      if lMonitor.ShouldReviewApp('Teams', lMetadata, lRules) then
      begin
        Writeln('SELFTEST FAILED: review rule should require all include keys to match');
        Exit(1);
      end;

      lMetadata := TChatAppMetadata.Create(
        'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
        '',
        '--profile-directory=Default --teams');
      if not lMonitor.ShouldReviewApp('Teams', lMetadata, lRules) then
      begin
        Writeln('SELFTEST FAILED: review rule should match when all include keys match');
        Exit(1);
      end;
    finally
      lMonitor.Free;
    end;
  finally
    lIniFile.Free;
    if TFile.Exists(lSettingsFileName) then
      TFile.Delete(lSettingsFileName);
  end;
end;

function RunUnreadWindowsSelfTest: Integer;
var
  lApps: TArray<TChatAppSnapshot>;
  lDir: string;
  lIniFile: TMemIniFile;
  lMaskFileName: string;
  lMonitor: TChatMonitor;
  lUnread: TArray<HWND>;
begin
  Result := 0;
  lDir := TPath.Combine(TPath.GetTempPath, TPath.GetGUIDFileName);
  TDirectory.CreateDirectory(lDir);
  lMaskFileName := TPath.Combine(lDir, 'chat-mask.txt');
  try
    TFile.WriteAllText(lMaskFileName, 'caption=*Teams*', TEncoding.UTF8);
    lIniFile := TMemIniFile.Create(TPath.Combine(lDir, 'settings.ini'), TEncoding.UTF8, False);
    try
      lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
      lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', False);
      lIniFile.WriteString('ChatMonitor', 'ReviewMaskFile', lMaskFileName);
      lMonitor := TChatMonitor.Create(lIniFile);
      try
        SetLength(lApps, 3);
        lApps[0].Wnd := 100;
        lApps[0].Caption := 'Teams (3)';
        lApps[1].Wnd := 101;
        lApps[1].Caption := 'Teams (0)';
        lApps[2].Wnd := 102;
        lApps[2].Caption := '(123) YouTube';
        lMonitor.ProcessSnapshot(lApps);
        lUnread := lMonitor.GetUnreadWindows;
        if (Length(lUnread) <> 1) or (lUnread[0] <> 100) then
          raise Exception.Create('Unread snapshot did not reuse configured chat detection with sounds off');
        lApps[0].Caption := 'Teams (0)';
        lMonitor.ProcessSnapshot(lApps);
        if Length(lMonitor.GetUnreadWindows) <> 0 then
          raise Exception.Create('Read chat remained in unread snapshot');
        Writeln('CHAT UNREAD SNAPSHOT PASS');
      finally
        lMonitor.Free;
      end;
    finally
      lIniFile.Free;
    end;
  except
    on lException: Exception do
    begin
      Writeln('SELFTEST FAILED: ' + lException.Message);
      Result := 1;
    end;
  end;
  TFile.Delete(lMaskFileName);
  TDirectory.Delete(lDir);
end;

function RunMetadataCachePolicySelfTest: Integer;
var
  lKey: string;
  lMetadata: IChatAppMetadata;
  lLoadState: IChatAppMetadataLoadState;
begin
  Result := 0;
  lKey := TChatMonitor.BuildMetadataCacheKey(HWND($1234), 42, 1000);
  if lKey <> TChatMonitor.BuildMetadataCacheKey(HWND($1234), 42, 1000) then
  begin
    Writeln('SELFTEST FAILED: metadata cache key must be stable for one window of one process instance');
    Exit(1);
  end;
  if (lKey = TChatMonitor.BuildMetadataCacheKey(HWND($1234), 42, 1001))
    or (lKey = TChatMonitor.BuildMetadataCacheKey(HWND($1234), 43, 1000))
    or (lKey = TChatMonitor.BuildMetadataCacheKey(HWND($1235), 42, 1000)) then
  begin
    Writeln('SELFTEST FAILED: metadata cache key must change with window handle, PID or process start time');
    Exit(1);
  end;

  if TChatMonitor.ShouldReloadIncompleteMetadata(True, 0, 24 * 60 * 60 * 1000) then
  begin
    Writeln('SELFTEST FAILED: complete metadata must not be reloaded while its window lives');
    Exit(1);
  end;
  if TChatMonitor.ShouldReloadIncompleteMetadata(False, 10000, 10000 + cMetadataIncompleteRetryMs - 1) then
  begin
    Writeln('SELFTEST FAILED: incomplete metadata must not be reloaded before the retry delay');
    Exit(1);
  end;
  if not TChatMonitor.ShouldReloadIncompleteMetadata(False, 10000, 10000 + cMetadataIncompleteRetryMs) then
  begin
    Writeln('SELFTEST FAILED: incomplete metadata must be reloaded after the retry delay');
    Exit(1);
  end;

  lMetadata := TChatAppMetadata.Create('a.exe', '', '', False);
  if (not Supports(lMetadata, IChatAppMetadataLoadState, lLoadState)) or lLoadState.GetComplete then
  begin
    Writeln('SELFTEST FAILED: incomplete metadata must report its load state');
    Exit(1);
  end;
  lMetadata := TChatAppMetadata.Create('a.exe', '', '');
  if (not Supports(lMetadata, IChatAppMetadataLoadState, lLoadState)) or (not lLoadState.GetComplete) then
  begin
    Writeln('SELFTEST FAILED: metadata created without a load state must count as complete');
    Exit(1);
  end;
  Writeln('CHAT METADATA CACHE POLICY PASS');
end;

function RunExternalUnreadSelfTest: Integer;
var
  g: TGarbos;
  lApps: TArray<TChatAppSnapshot>;
  lBeeperUnread: Boolean;
  lDir: string;
  lHasTeamsBadge: Boolean;
  lIniFile: TMemIniFile;
  lMaskFileName: string;
  lMonitor: TChatMonitor;
  lUnread: TArray<HWND>;
begin
  Result := 0;
  lDir := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.ChatExternal.' + TPath.GetGUIDFileName);
  TDirectory.CreateDirectory(lDir);
  lMaskFileName := TPath.Combine(lDir, 'chat-mask.txt');
  try
    try
      TFile.WriteAllText(
        lMaskFileName,
        'AppUserModelID=*teams*' + sLineBreak +
        'filename=*Beeper.exe' + sLineBreak +
        'AppUserModelID=com.automattic.beeper.desktop',
        TEncoding.UTF8);

      g := Default(TGarbos);
      GC(lIniFile, TMemIniFile.Create(TPath.Combine(lDir, 'settings.ini'), TEncoding.UTF8, False), g);
      lIniFile.WriteBool('ChatMonitor', 'Enabled', True);
      lIniFile.WriteBool('ChatMonitor', 'SoundEnabled', False);
      lIniFile.WriteString('ChatMonitor', 'ReviewMaskFile', lMaskFileName);

      GC(lMonitor, TChatMonitor.Create(lIniFile), g);
      lHasTeamsBadge := True;
      lBeeperUnread := True;
      lMonitor.fMetadataResolver :=
        function(aWnd: hWnd): IChatAppMetadata
        begin
          case NativeUInt(aWnd) of
            200:
              Result := TChatAppMetadata.Create(
                'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
                'teams.microsoft.com-EC3AC78B_sgbv0bttxw9p2!App',
                '--profile-directory="Profile 2"');
            201:
              Result := TChatAppMetadata.Create(
                'C:\Users\pawel\AppData\Local\Programs\BeeperTexts\Beeper.exe',
                'com.automattic.beeper.desktop',
                '');
          else
            Result := nil;
          end;
        end;
      lMonitor.fWpnBadgeLoader :=
        function(aTarget: TDictionary<string, Boolean>): Boolean
        begin
          aTarget.Clear;
          if lHasTeamsBadge then
            aTarget.AddOrSetValue('teams.microsoft.com-EC3AC78B_sgbv0bttxw9p2!App', True);
          Result := True;
        end;
      lMonitor.fBeeperUnreadChecker :=
        function: Boolean
        begin
          Result := lBeeperUnread;
        end;

      SetLength(lApps, 2);
      lApps[0].Wnd := HWND(200);
      lApps[0].Caption := 'Chat | Microsoft Teams';
      lApps[1].Wnd := HWND(201);
      lApps[1].Caption := 'Beeper | SeaForest';

      lMonitor.ProcessSnapshot(lApps);
      lUnread := lMonitor.GetUnreadWindows;
      if Length(lUnread) <> 2 then
        raise Exception.CreateFmt('Expected both OEC Teams PWA and Beeper unread, got %d', [Length(lUnread)]);

      lHasTeamsBadge := False;
      lMonitor.ProcessSnapshot(lApps);
      lUnread := lMonitor.GetUnreadWindows;
      if (Length(lUnread) <> 1) or (lUnread[0] <> HWND(201)) then
        raise Exception.Create('Clearing OEC Teams PWA badge must leave only Beeper unread');

      lBeeperUnread := False;
      lMonitor.ProcessSnapshot(lApps);
      if Length(lMonitor.GetUnreadWindows) <> 0 then
        raise Exception.Create('Clearing Beeper unread must leave zero unread windows');

      Writeln('CHAT EXTERNAL UNREAD PASS');
    except
      on lException: Exception do
      begin
        Writeln('SELFTEST FAILED: ' + lException.Message);
        Result := 1;
      end;
    end;
  finally
    if TDirectory.Exists(lDir) then
      TDirectory.Delete(lDir, True);
  end;
end;

function RunChatMonitorSelfTests(const aArg: string): Integer;
begin
  if SameText(aArg, '--self-test-chat-unread-snapshot') then
    Exit(RunUnreadWindowsSelfTest);
  Result := -1;
  if SameText(aArg, cUnreadCaptionSelfTestArg) then
  begin
    try
      Result := RunUnreadCaptionSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cCommandLineParamsSelfTestArg) then
  begin
    try
      Result := RunCommandLineParamsSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cReviewRuleConjunctionSelfTestArg) then
  begin
    try
      Result := RunReviewRuleConjunctionSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cSoundFallbackSelfTestArg) then
  begin
    try
      Result := RunSoundFallbackSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cSoundToggleThrottleSelfTestArg) then
  begin
    try
      Result := RunSoundToggleThrottleSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cSoundThrottleFailureRetrySelfTestArg) then
  begin
    try
      Result := RunSoundThrottleFailureRetrySelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cSoundIntervalRespectedSelfTestArg) then
  begin
    try
      Result := RunSoundIntervalRespectedSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cMetadataPrefetchPolicySelfTestArg) then
  begin
    if TChatMonitor.ShouldPrefetchMetadataInParallel then
    begin
      Writeln('SELFTEST FAILED: chat metadata prefetch must avoid parallel COM metadata retrieval');
      Result := 1;
    end else begin
      Result := 0;
    end;
  end else if SameText(aArg, cMetadataCachePolicySelfTestArg) then
  begin
    try
      Result := RunMetadataCachePolicySelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end else if SameText(aArg, cExternalUnreadSelfTestArg) then
  begin
    try
      Result := RunExternalUnreadSelfTest;
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  end;
end;

{ TChatAppMetadata }

constructor TChatAppMetadata.Create(
  const aFileName: string;
  const aAppUserModelID: string;
  const aCommandLineParams: string);
begin
  Create(aFileName, aAppUserModelID, aCommandLineParams, True);
end;

constructor TChatAppMetadata.Create(
  const aFileName: string;
  const aAppUserModelID: string;
  const aCommandLineParams: string;
  const aComplete: Boolean);
begin
  inherited Create;
  fFileName := aFileName;
  fAppUserModelID := aAppUserModelID;
  fCommandLineParams := aCommandLineParams;
  fComplete := aComplete;
  fLoadedAt := GetTickCount64;
end;

function TChatAppMetadata.GetAppUserModelID: string;
begin
  Result := fAppUserModelID;
end;

function TChatAppMetadata.GetCommandLineParams: string;
begin
  Result := fCommandLineParams;
end;

function TChatAppMetadata.GetComplete: Boolean;
begin
  Result := fComplete;
end;

function TChatAppMetadata.GetFileName: string;
begin
  Result := fFileName;
end;

function TChatAppMetadata.GetLoadedAt: UInt64;
begin
  Result := fLoadedAt;
end;

{ TChatMonitor }

class function TChatMonitor.AnyRuleNeedsMetadata(const aRules: TReviewRuleArray): Boolean;
var
  lRule: TReviewRule;
begin
  for lRule in aRules do
    if (lRule.FileNameMask <> '') or (lRule.AppUserModelIDMask <> '') or (lRule.CmdParamsMask <> '')
      or (lRule.ExcludeFileNameMask <> '') or (lRule.ExcludeAppUserModelIDMask <> '') or (lRule.ExcludeCmdParamsMask <> '') then
      Exit(True);

  Result := False;
end;

constructor TChatMonitor.Create(aSettings: TMemIniFile);
var
  lCacheConfig: TMaxCacheConfig;
begin
  inherited Create;
  fCancel := TEvent.Create(nil, True, False, '');
  fMonitoredApps := TDictionary<hWnd, TMonitoredAppState>.Create;
  fSoundThrottling := TDictionary<string, TDateTime>.Create;
  fOwnConfigCache := True;
  fConfigCache := TConfigCache.Create(ExtractFilePath(ParamStr(0)));
  fWpnDatabasePath := GetDefaultWpnDatabasePath;
  fBeeperDatabasePath := GetDefaultBeeperDatabasePath;

  lCacheConfig := TMaxCacheConfig.Default;
  lCacheConfig.CaseSensitiveKeys := False;
  // Entries live as long as their window, so idle ones (closed windows) must be swept.
  lCacheConfig.SweepIntervalMs := cMetadataSweepIntervalMs;
  fMetadataCache := TMaxCache.New(lCacheConfig);

  LoadConfiguration(aSettings);
end;

destructor TChatMonitor.Destroy;
begin
  fCancel.Free;
  fSoundThrottling.Free;
  fMonitoredApps.Free;
  if fOwnConfigCache and Assigned(fConfigCache) then
    fConfigCache.Free;
  inherited;
end;

procedure TChatMonitor.RequestStop;
begin
  fCancel.SetEvent;
end;

class function TChatMonitor.BuildMetadataCacheKey(const aWnd: hWnd; const aPid: Cardinal;
  const aStartedAt: Int64): string;
begin
  Result := Format('%s:%d:%d', [IntToHex(NativeInt(aWnd), SizeOf(NativeInt) * 2), aPid, aStartedAt]);
end;

class function TChatMonitor.ShouldReloadIncompleteMetadata(const aComplete: Boolean;
  const aLoadedAt, aNow: UInt64): Boolean;
begin
  Result := (not aComplete) and (aNow >= aLoadedAt) and (aNow - aLoadedAt >= cMetadataIncompleteRetryMs);
end;

function TChatMonitor.GetMetadataCached(const aWnd: hWnd): IChatAppMetadata;
var
  lCacheKey: string;
  lCacheValue: IInterface;
  lHasStartedAt: Boolean;
  lLoader: TFunc<IInterface>;
  lLoadState: IChatAppMetadataLoadState;
  lMetadata: IChatAppMetadata;
  lOptions: TMaxCacheOptions;
  lPid: Cardinal;
  lStartedAt: Int64;
begin
  if fCancel.WaitFor(0) = wrSignaled then
    Exit(nil);

  // Metadata belongs to one window of one process instance and cannot change while that process lives.
  // Keying by the process start time as well lets a reused window handle or PID load fresh data, while
  // an unchanged window is read only once.
  lPid := maxLogic.Windows.Desktop.RetrievePID(aWnd);
  lStartedAt := 0;
  lHasStartedAt := (lPid <> 0) and TryGetProcessStartedAtUtcMilliseconds(lPid, lStartedAt);
  if not lHasStartedAt then
    lStartedAt := 0;
  lCacheKey := BuildMetadataCacheKey(aWnd, lPid, lStartedAt);

  lLoader :=
    function: IInterface
    var
      lComplete: Boolean;
      lFileName: string;
      lWindow: TWindowSnapshot;
    begin
      lFileName := '';
      lWindow := Default(TWindowSnapshot);
      // Without a process identity there is nothing more to ask; retry later in case it was transient.
      lComplete := lHasStartedAt;

      try
        lFileName := maxLogic.Windows.Desktop.GetFileName(aWnd);
      except
        lFileName := '';
      end;

      if lHasStartedAt and (fCancel.WaitFor(0) <> wrSignaled) then
      begin
        // In-process and bounded: no helper process and no WMI query (see CollectWindowMetadata).
        try
          if not CollectWindowMetadata(aWnd, lPid, lStartedAt, [wmIdentity, wmCommandLine], lWindow) then
            lComplete := False;
        except
          on lException: Exception do
          begin
            lComplete := False;
            OutputDebugString(PChar('Chat monitor metadata: ' + lException.Message));
          end;
        end;
      end;
      Result := TChatAppMetadata.Create(lFileName, lWindow.AppUserModelID, lWindow.CommandLineParams, lComplete);
    end;

  lOptions := TMaxCacheOptions.Create;
  try
    lOptions.IdleMs := cMetadataIdleMs;
    try
      lCacheValue := fMetadataCache.GetOrCreate(cMetadataCacheNamespace, lCacheKey, lLoader, lOptions);
      if Supports(lCacheValue, IChatAppMetadataLoadState, lLoadState) and
        ShouldReloadIncompleteMetadata(lLoadState.GetComplete, lLoadState.GetLoadedAt, GetTickCount64) then
      begin
        fMetadataCache.Invalidate(cMetadataCacheNamespace, lCacheKey);
        lCacheValue := fMetadataCache.GetOrCreate(cMetadataCacheNamespace, lCacheKey, lLoader, lOptions);
      end;
    except
      lCacheValue := nil;
    end;
  finally
    lOptions.Free;
  end;

  if Supports(lCacheValue, IChatAppMetadata, lMetadata) then
    Result := lMetadata
  else
    Result := nil;
end;

class function TChatMonitor.HasUnreadMessageCountInCaption(const aCaption: string): Boolean;
var
  lDigitCount: Integer;
  lHasNonZeroDigit: Boolean;
  lIndex: Integer;
  lIsNonZeroDigit: Boolean;
  lLen: Integer;
  lScanIndex: Integer;
begin
  Result := False;
  lLen := Length(aCaption);
  if lLen < 2 then
    Exit;

  for lIndex := 1 to lLen do
  begin
    if IsUnreadCounterStartChar(aCaption[lIndex]) then
    begin
      lScanIndex := lIndex + 1;
      while (lScanIndex <= lLen) and IsUnreadCounterPaddingChar(aCaption[lScanIndex]) do
        Inc(lScanIndex);

      lDigitCount := 0;
      lHasNonZeroDigit := False;
      while (lScanIndex <= lLen) and IsUnreadCounterDigit(aCaption[lScanIndex], lIsNonZeroDigit) do
      begin
        if lIsNonZeroDigit then
          lHasNonZeroDigit := True;
        Inc(lDigitCount);
        Inc(lScanIndex);
      end;

      if (lDigitCount > 0) and lHasNonZeroDigit then
      begin
        while (lScanIndex <= lLen) and IsUnreadCounterPaddingChar(aCaption[lScanIndex]) do
          Inc(lScanIndex);
        if (lScanIndex <= lLen) and IsUnreadCounterTerminatorChar(aCaption[lScanIndex]) then
          Exit(True);
      end;
    end;
  end;
end;

class function TChatMonitor.IsUnreadCounterDigit(aChar: Char; out aIsNonZeroDigit: Boolean): Boolean;
var
  lNumericValue: Double;
begin
  Result := aChar.IsDigit;
  if not Result then
  begin
    aIsNonZeroDigit := False;
    Exit;
  end;

  lNumericValue := aChar.GetNumericValue;
  aIsNonZeroDigit := (lNumericValue > 0);
end;

class function TChatMonitor.IsUnreadCounterPaddingChar(aChar: Char): Boolean;
begin
  case aChar of
    #9, #10, #13, ' ':
      Exit(True);
  end;

  Result := (aChar = #$200B) or (aChar = #$200C) or (aChar = #$200D)
    or (aChar = #$200E) or (aChar = #$200F)
    or (aChar = #$202A) or (aChar = #$202B) or (aChar = #$202C)
    or (aChar = #$202D) or (aChar = #$202E)
    or (aChar = #$2066) or (aChar = #$2067) or (aChar = #$2068) or (aChar = #$2069)
    or (aChar = #$FEFF);
end;

class function TChatMonitor.IsUnreadCounterStartChar(aChar: Char): Boolean;
begin
  Result := (aChar = '(') or (aChar = #$FF08);
end;

class function TChatMonitor.IsUnreadCounterTerminatorChar(aChar: Char): Boolean;
begin
  Result := (aChar = ')') or (aChar = #$FF09);
end;

procedure TChatMonitor.LoadConfiguration(aIni: TMemIniFile);
begin
  fEnabled := aIni.ReadBool('ChatMonitor', 'Enabled', False);
  fSoundEnabled := aIni.ReadBool('ChatMonitor', 'SoundEnabled', True);
  if not fEnabled then
    Exit;

  fUnreadMessageSound := aIni.ReadString('ChatMonitor', 'UnreadMessageSound', '');
  fUnreadMessageSoundInterval := aIni.ReadInteger('ChatMonitor', 'UnreadMessageSoundIntervalSeconds', 30);
  fPwaClosedSound := aIni.ReadString('ChatMonitor', 'PwaClosedSound', '');
  fReviewMaskFileName := aIni.ReadString('ChatMonitor', 'ReviewMaskFile', 'ChatReviewMask.txt');
end;

function TChatMonitor.MatchesReviewRule(
  const aAppCaption: string;
  const aMetadata: IChatAppMetadata;
  const aRule: TReviewRule): Boolean;
var
  lHasIncludeMask: Boolean;
begin
  // Include masks are conjunctive: each populated key must match (logical AND).
  lHasIncludeMask := False;
  Result := True;

  if aRule.CaptionMask <> '' then
  begin
    lHasIncludeMask := True;
    if not StringMatches(aAppCaption, aRule.CaptionMask, False) then
      Exit(False);
  end;

  if aRule.FileNameMask <> '' then
  begin
    lHasIncludeMask := True;
    if (not Assigned(aMetadata)) or (not StringMatches(aMetadata.FileName, aRule.FileNameMask, False)) then
      Exit(False);
  end;

  if aRule.AppUserModelIDMask <> '' then
  begin
    lHasIncludeMask := True;
    if (not Assigned(aMetadata)) or (not StringMatches(aMetadata.AppUserModelID, aRule.AppUserModelIDMask, False)) then
      Exit(False);
  end;

  if aRule.CmdParamsMask <> '' then
  begin
    lHasIncludeMask := True;
    if (not Assigned(aMetadata)) or (not StringMatches(aMetadata.CommandLineParams, aRule.CmdParamsMask, False)) then
      Exit(False);
  end;

  Result := lHasIncludeMask;
end;

function TChatMonitor.MatchesReviewExcludeRule(
  const aAppCaption: string;
  const aMetadata: IChatAppMetadata;
  const aRule: TReviewRule): Boolean;
begin
  Result := ((aRule.ExcludeCaptionMask <> '') and StringMatches(aAppCaption, aRule.ExcludeCaptionMask, False));
  if Result then
    Exit(True);

  if not Assigned(aMetadata) then
    Exit(False);

  Result := ((aRule.ExcludeFileNameMask <> '') and StringMatches(aMetadata.FileName, aRule.ExcludeFileNameMask, False))
    or ((aRule.ExcludeAppUserModelIDMask <> '') and StringMatches(aMetadata.AppUserModelID, aRule.ExcludeAppUserModelIDMask, False))
    or ((aRule.ExcludeCmdParamsMask <> '') and StringMatches(aMetadata.CommandLineParams, aRule.ExcludeCmdParamsMask, False));
end;

class function TChatMonitor.ParseCommandLineParams(const aCommandLine: string): string;
var
  lCommandLine: string;
  lLen: Integer;
  lSplitIndex: Integer;
begin
  lCommandLine := Trim(aCommandLine);
  if lCommandLine = '' then
    Exit('');

  lLen := Length(lCommandLine);
  if StartsText('"', lCommandLine) then
  begin
    lSplitIndex := PosEx('"', lCommandLine, 2);
    if lSplitIndex <= 0 then
      Exit('');
    Inc(lSplitIndex);
  end
  else
  begin
    lSplitIndex := 1;
    while (lSplitIndex <= lLen) and not CharInSet(lCommandLine[lSplitIndex], [#9, #10, #13, ' ']) do
      Inc(lSplitIndex);
    if lSplitIndex > lLen then
      Exit('');
  end;

  while (lSplitIndex <= lLen) and CharInSet(lCommandLine[lSplitIndex], [#9, #10, #13, ' ']) do
    Inc(lSplitIndex);
  if lSplitIndex > lLen then
    Exit('');

  Result := Copy(lCommandLine, lSplitIndex, MaxInt);
end;

function TChatMonitor.PlaySoundFile(const aFileName: string; const aThrottleSeconds: Integer): Boolean;
var
  lHasSoundFile: Boolean;
  lFullPath: string;
  lKey: string;
  lLastPlayedTime: TDateTime;
  lPlayStarted: BOOL;
  lPlayedAt: TDateTime;
  lThrottleSeconds: Integer;
begin
  Result := False;
  if not fSoundEnabled then
    Exit(False);

  if aFileName = '' then
    Exit(False);

  lFullPath := aFileName;
  if TPath.IsRelativePath(lFullPath) then
    lFullPath := TPath.Combine(ExtractFilePath(ParamStr(0)), aFileName);

  lThrottleSeconds := aThrottleSeconds;
  if lThrottleSeconds < 0 then
    lThrottleSeconds := 0;

  lKey := lFullPath.ToLower;
  if (lThrottleSeconds > 0) and fSoundThrottling.TryGetValue(lKey, lLastPlayedTime) then
    if SecondsBetween(Now, lLastPlayedTime) < lThrottleSeconds then
      Exit(False);

  lHasSoundFile := TFile.Exists(lFullPath);
  lPlayStarted := False;
  if lHasSoundFile then
    lPlayStarted := gPlaySoundProc(PChar(lFullPath), 0, SND_FILENAME or SND_ASYNC);

  if (not lHasSoundFile) or (not lPlayStarted) then
    Result := (gMessageBeepProc(MB_ICONASTERISK) <> False)
  else
    Result := True;

  if Result then
  begin
    lPlayedAt := Now;
    fSoundThrottling.AddOrSetValue(lKey, lPlayedAt);
  end;
end;

class function TChatMonitor.ShouldPrefetchMetadataInParallel: Boolean;
begin
  Result := False;
end;

function TChatMonitor.ResolveMetadata(const aWnd: hWnd): IChatAppMetadata;
begin
  if Assigned(fMetadataResolver) then
    Exit(fMetadataResolver(aWnd));

  Result := GetMetadataCached(aWnd);
end;

function TChatMonitor.HasUnreadMessagesForApp(
  const aCaption: string;
  const aMetadata: IChatAppMetadata;
  var aWpnBadgesLoaded: Boolean;
  aWpnBadges: TDictionary<string, Boolean>;
  var aBeeperChecked: Boolean;
  var aBeeperHasUnread: Boolean): Boolean;
var
  lAppId: string;
begin
  if HasUnreadMessageCountInCaption(aCaption) then
    Exit(True);

  if not Assigned(aMetadata) then
    Exit(False);

  lAppId := Trim(aMetadata.AppUserModelID);
  if (lAppId <> '') and Assigned(aWpnBadges) then
  begin
    if not aWpnBadgesLoaded then
    begin
      aWpnBadgesLoaded := True;
      if Assigned(fWpnBadgeLoader) then
        fWpnBadgeLoader(aWpnBadges)
      else
        LoadWpnUnreadBadges(fWpnDatabasePath, aWpnBadges);
    end;
    if aWpnBadges.ContainsKey(lAppId) then
      Exit(True);
  end;

  if IsBeeperWindowMetadata(aMetadata.FileName, lAppId) then
  begin
    if not aBeeperChecked then
    begin
      aBeeperChecked := True;
      if Assigned(fBeeperUnreadChecker) then
        aBeeperHasUnread := fBeeperUnreadChecker()
      else
        aBeeperHasUnread := HasBeeperUnreadMessages(fBeeperDatabasePath);
    end;
    if aBeeperHasUnread then
      Exit(True);
  end;

  Result := False;
end;

function TChatMonitor.PrefetchMetadataInParallel(
  const aApps: TArray<TChatAppSnapshot>): TArray<IChatAppMetadata>;
var
  lIndex: Integer;
  lMetadata: TArray<IChatAppMetadata>;
begin
  SetLength(lMetadata, Length(aApps));
  if Length(aApps) = 0 then
    Exit(lMetadata);

  for lIndex := 0 to High(aApps) do
  begin
    if fCancel.WaitFor(0) = wrSignaled then
      Break;
    try
      lMetadata[lIndex] := ResolveMetadata(aApps[lIndex].Wnd);
    except
      lMetadata[lIndex] := nil;
    end;
  end;
  Result := lMetadata;
end;

function TChatMonitor.GetUnreadWindows: TArray<HWND>;
var
  lCount: Integer;
  lEntry: TPair<HWND, TMonitoredAppState>;
begin
  // Copy only after ProcessSnapshot completes; the form publishes this immutable result.
  SetLength(Result, fMonitoredApps.Count);
  lCount := 0;
  for lEntry in fMonitoredApps do
    if lEntry.Value.HasUnreadMessages then
    begin
      Result[lCount] := lEntry.Key;
      Inc(lCount);
    end;
  SetLength(Result, lCount);
end;

procedure TChatMonitor.Process;
var
  lAppList: TAppList;
  lApps: TArray<TChatAppSnapshot>;
  lIndex: Integer;
begin
  if not fEnabled then
    Exit;

  lAppList := TAppList.Create;
  try
    lAppList.Update;
    SetLength(lApps, lAppList.Count);
    for lIndex := 0 to lAppList.Count - 1 do
    begin
      lApps[lIndex].Wnd := lAppList[lIndex].Wnd;
      lApps[lIndex].Caption := lAppList[lIndex].Caption;
    end;
  finally
    lAppList.Free;
  end;

  ProcessSnapshot(lApps);
end;

procedure TChatMonitor.ProcessSnapshot(const aApps: TArray<TChatAppSnapshot>);
var
  g: TGarbos;
  lAppMetadata: IChatAppMetadata;
  lBeeperChecked: Boolean;
  lBeeperHasUnread: Boolean;
  lFoundApps: TDictionary<hWnd, TMonitoredAppState>;
  lIndex: Integer;
  lMetadata: TArray<IChatAppMetadata>;
  lNewState: TMonitoredAppState;
  lOldState: TMonitoredAppState;
  lRequiresMetadata: Boolean;
  lReviewRules: TReviewRuleArray;
  lWnd: hWnd;
  lWpnBadges: TDictionary<string, Boolean>;
  lWpnBadgesLoaded: Boolean;
begin
  if (not fEnabled) or (fCancel.WaitFor(0) = wrSignaled) then
    Exit;

  lReviewRules := fConfigCache.GetReviewRules(fReviewMaskFileName);
  lRequiresMetadata := AnyRuleNeedsMetadata(lReviewRules);
  SetLength(lMetadata, 0);
  if lRequiresMetadata then
    lMetadata := PrefetchMetadataInParallel(aApps);
  if fCancel.WaitFor(0) = wrSignaled then
    Exit;

  g := Default(TGarbos);
  GC(lWpnBadges, TDictionary<string, Boolean>.Create(TFastCaseAwareComparer.OrdinalIgnoreCase), g);
  lWpnBadgesLoaded := False;
  lBeeperChecked := False;
  lBeeperHasUnread := False;

  lFoundApps := TDictionary<hWnd, TMonitoredAppState>.Create;
  try
    for lIndex := 0 to High(aApps) do
    begin
      if lRequiresMetadata and (Length(lMetadata) > lIndex) then
        lAppMetadata := lMetadata[lIndex]
      else
        lAppMetadata := nil;

      if not ShouldReviewApp(aApps[lIndex].Caption, lAppMetadata, lReviewRules) then
        Continue;

      // Caption-only rules still need cached metadata for WPN badge and Beeper unread checks.
      if (not Assigned(lAppMetadata)) and (not HasUnreadMessageCountInCaption(aApps[lIndex].Caption)) then
      begin
        try
          lAppMetadata := ResolveMetadata(aApps[lIndex].Wnd);
        except
          lAppMetadata := nil;
        end;
      end;

      lNewState.HasUnreadMessages := HasUnreadMessagesForApp(
        aApps[lIndex].Caption,
        lAppMetadata,
        lWpnBadgesLoaded,
        lWpnBadges,
        lBeeperChecked,
        lBeeperHasUnread);
      lNewState.IsPwa := Assigned(lAppMetadata)
        and SameText(ExtractFileName(lAppMetadata.FileName), 'msedge.exe');

      if fMonitoredApps.TryGetValue(aApps[lIndex].Wnd, lOldState) then
        lNewState.LastSoundPlayed := lOldState.LastSoundPlayed
      else
        lNewState.LastSoundPlayed := 0;

      lFoundApps.AddOrSetValue(aApps[lIndex].Wnd, lNewState);
    end;

    for lWnd in fMonitoredApps.Keys do
      if not lFoundApps.ContainsKey(lWnd) then
        if fMonitoredApps[lWnd].IsPwa then
          PlaySoundFile(fPwaClosedSound);

    for lWnd in lFoundApps.Keys do
    begin
      lNewState := lFoundApps[lWnd];
      if lNewState.HasUnreadMessages then
      begin
        if SecondsBetween(Now, lNewState.LastSoundPlayed) > fUnreadMessageSoundInterval then
        begin
          if PlaySoundFile(fUnreadMessageSound, fUnreadMessageSoundInterval) then
          begin
            lNewState.LastSoundPlayed := Now;
            lFoundApps[lWnd] := lNewState;
          end;
        end;
      end;
    end;

    fMonitoredApps.Free;
    fMonitoredApps := lFoundApps;
    lFoundApps := nil;
  finally
    if Assigned(lFoundApps) then
      lFoundApps.Free;
  end;
end;

procedure TChatMonitor.SetSoundEnabled(const aValue: Boolean);
begin
  fSoundEnabled := aValue;
end;

function TChatMonitor.ShouldReviewApp(
  const aAppCaption: string;
  const aMetadata: IChatAppMetadata;
  const aRules: TReviewRuleArray): Boolean;
var
  lRule: TReviewRule;
  lExcludeMatches: Boolean;
  lIncludeMatches: Boolean;
begin
  if Length(aRules) = 0 then
    Exit(False);

  lExcludeMatches := False;
  lIncludeMatches := False;

  for lRule in aRules do
  begin
    if MatchesReviewExcludeRule(aAppCaption, aMetadata, lRule) then
      lExcludeMatches := True;

    if MatchesReviewRule(aAppCaption, aMetadata, lRule) then
      lIncludeMatches := True;
  end;

  Result := lIncludeMatches and not lExcludeMatches;
end;

procedure TChatMonitor.UseConfigCache(aConfigCache: TConfigCache);
begin
  if not Assigned(aConfigCache) then
    Exit;

  if fOwnConfigCache and Assigned(fConfigCache) then
    fConfigCache.Free;
  fConfigCache := aConfigCache;
  fOwnConfigCache := False;
end;

end.
