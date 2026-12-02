unit ActiveAppView.UnreadSources;

interface

uses
  System.Generics.Collections;

function GetDefaultBeeperDatabasePath: string;
function GetDefaultWpnDatabasePath: string;
function HasBeeperUnreadMessages(const aDatabasePath: string; const aNowUnixMs: Int64 = 0): Boolean;
function HasUnreadWpnBadgePayload(const aPayload: string): Boolean;
function IsBeeperThreadUnread(
  const aThreadId: string;
  const aThreadJson: string;
  const aTimestampMs: Int64;
  const aNowUnixMs: Int64;
  const aMutedRoomIds: THashSet<string>;
  const aHiddenThreadIds: THashSet<string>): Boolean;
function IsBeeperWindowMetadata(const aFileName, aAppUserModelID: string): Boolean;
function LoadWpnUnreadBadges(const aDatabasePath: string; aTarget: TDictionary<string, Boolean>): Boolean;
function RunUnreadSourcesSelfTests(const aArg: string): Integer;

implementation

uses
  System.DateUtils, System.IOUtils, System.JSON, System.Math, System.StrUtils, System.SyncObjs, System.SysUtils,
  Winapi.ShlObj, Winapi.Windows,
  AutoFree, maxLogic.IOUtils, maxLogic.StrUtils;

const
  cBeeperAppUserModelID = 'com.automattic.beeper.desktop';
  cBeeperExeName = 'Beeper.exe';
  cSqliteBusyTimeoutMs = 250;
  cSqliteDone = 101;
  cSqliteOk = 0;
  cSqliteOpenCreate = $00000004;
  cSqliteOpenNoMutex = $00008000;
  cSqliteOpenReadOnly = $00000001;
  cSqliteOpenReadWrite = $00000002;
  cSqliteRow = 100;
  cUnreadSourcesSelfTestArg = '--self-test-unread-sources';

type
  TSqlite3OpenV2 = function(aFileName: PAnsiChar; out aDb: Pointer; aFlags: Integer;
    aVfs: PAnsiChar): Integer; cdecl;
  TSqlite3CloseV2 = function(aDb: Pointer): Integer; cdecl;
  TSqlite3BusyTimeout = function(aDb: Pointer; aMs: Integer): Integer; cdecl;
  TSqlite3PrepareV2 = function(aDb: Pointer; aSql: PAnsiChar; aByteCount: Integer;
    out aStmt: Pointer; aTail: PPointer): Integer; cdecl;
  TSqlite3Step = function(aStmt: Pointer): Integer; cdecl;
  TSqlite3Finalize = function(aStmt: Pointer): Integer; cdecl;
  TSqlite3ColumnBlob = function(aStmt: Pointer; aCol: Integer): Pointer; cdecl;
  TSqlite3ColumnBytes = function(aStmt: Pointer; aCol: Integer): Integer; cdecl;
  TSqlite3ColumnInt64 = function(aStmt: Pointer; aCol: Integer): Int64; cdecl;
  TSqlite3Exec = function(aDb: Pointer; aSql: PAnsiChar; aCallback: Pointer; aArg: Pointer;
    aErrMsg: PPAnsiChar): Integer; cdecl;
  TSqlite3Free = procedure(aPtr: Pointer); cdecl;

  TSqliteApi = record
    BusyTimeout: TSqlite3BusyTimeout;
    CloseV2: TSqlite3CloseV2;
    ColumnBlob: TSqlite3ColumnBlob;
    ColumnBytes: TSqlite3ColumnBytes;
    ColumnInt64: TSqlite3ColumnInt64;
    Exec: TSqlite3Exec;
    Finalize: TSqlite3Finalize;
    FreeMem: TSqlite3Free;
    Handle: HMODULE;
    Loaded: Boolean;
    OpenV2: TSqlite3OpenV2;
    PrepareV2: TSqlite3PrepareV2;
    Step: TSqlite3Step;
  end;

var
  gSqliteApi: TSqliteApi;
  gSqliteLock: TCriticalSection = nil;

function EnsureSqliteApiLoaded: Boolean;
var
  lDllPath: string;
  lHandle: HMODULE;
begin
  if not Assigned(gSqliteLock) then
    Exit(False);

  gSqliteLock.Enter;
  try
    if gSqliteApi.Loaded then
      Exit(gSqliteApi.Handle <> 0);

    gSqliteApi.Loaded := True;
    lDllPath := TPath.Combine(ExtractFilePath(ParamStr(0)), 'sqlite3.dll');
    if TFile.Exists(lDllPath) then
      lHandle := LoadLibrary(PChar(lDllPath))
    else
      lHandle := LoadLibrary('sqlite3.dll');
    if lHandle = 0 then
      Exit(False);

    gSqliteApi.OpenV2 := GetProcAddress(lHandle, 'sqlite3_open_v2');
    gSqliteApi.CloseV2 := GetProcAddress(lHandle, 'sqlite3_close_v2');
    if not Assigned(gSqliteApi.CloseV2) then
      gSqliteApi.CloseV2 := GetProcAddress(lHandle, 'sqlite3_close');
    gSqliteApi.BusyTimeout := GetProcAddress(lHandle, 'sqlite3_busy_timeout');
    gSqliteApi.PrepareV2 := GetProcAddress(lHandle, 'sqlite3_prepare_v2');
    gSqliteApi.Step := GetProcAddress(lHandle, 'sqlite3_step');
    gSqliteApi.Finalize := GetProcAddress(lHandle, 'sqlite3_finalize');
    gSqliteApi.ColumnBlob := GetProcAddress(lHandle, 'sqlite3_column_blob');
    gSqliteApi.ColumnBytes := GetProcAddress(lHandle, 'sqlite3_column_bytes');
    gSqliteApi.ColumnInt64 := GetProcAddress(lHandle, 'sqlite3_column_int64');
    gSqliteApi.Exec := GetProcAddress(lHandle, 'sqlite3_exec');
    gSqliteApi.FreeMem := GetProcAddress(lHandle, 'sqlite3_free');

    if Assigned(gSqliteApi.OpenV2) and Assigned(gSqliteApi.CloseV2) and
      Assigned(gSqliteApi.PrepareV2) and Assigned(gSqliteApi.Step) and
      Assigned(gSqliteApi.Finalize) and Assigned(gSqliteApi.ColumnBlob) and
      Assigned(gSqliteApi.ColumnBytes) and Assigned(gSqliteApi.ColumnInt64) then
    begin
      gSqliteApi.Handle := lHandle;
      Exit(True);
    end;

    FreeLibrary(lHandle);
    gSqliteApi := Default(TSqliteApi);
    gSqliteApi.Loaded := True;
    Result := False;
  finally
    gSqliteLock.Leave;
  end;
end;

function ReadSqliteColumnUtf8(aStmt: Pointer; aCol: Integer): string;
var
  lBytes: TBytes;
  lLen: Integer;
  lPtr: Pointer;
begin
  Result := '';
  lLen := gSqliteApi.ColumnBytes(aStmt, aCol);
  if lLen <= 0 then
    Exit;

  lPtr := gSqliteApi.ColumnBlob(aStmt, aCol);
  if not Assigned(lPtr) then
    Exit;

  SetLength(lBytes, lLen);
  Move(lPtr^, lBytes[0], lLen);
  // Strip UTF-8 BOM if present in stored XML/JSON blobs.
  if (lLen >= 3) and (lBytes[0] = $EF) and (lBytes[1] = $BB) and (lBytes[2] = $BF) then
    Result := TEncoding.UTF8.GetString(lBytes, 3, lLen - 3)
  else
    Result := TEncoding.UTF8.GetString(lBytes);
end;

function GetKnownShellFolderPath(const aCsidl: Integer; const aEnvVar: string): string;
var
  lBuffer: array[0..MAX_PATH] of Char;
begin
  Result := Trim(GetEnvironmentVariable(aEnvVar));
  if Result <> '' then
    Exit;

  if Succeeded(SHGetFolderPath(0, aCsidl, 0, SHGFP_TYPE_CURRENT, @lBuffer[0])) then
    Result := PChar(@lBuffer[0]);
end;

function GetDefaultWpnDatabasePath: string;
var
  lLocalAppData: string;
begin
  lLocalAppData := GetKnownShellFolderPath(CSIDL_LOCAL_APPDATA, 'LOCALAPPDATA');
  if lLocalAppData = '' then
    Exit('');

  Result := CombinePath([lLocalAppData, 'Microsoft', 'Windows', 'Notifications', 'wpndatabase.db']);
end;

function GetDefaultBeeperDatabasePath: string;
var
  lAppData: string;
begin
  lAppData := GetKnownShellFolderPath(CSIDL_APPDATA, 'APPDATA');
  if lAppData = '' then
    Exit('');

  Result := CombinePath([lAppData, 'BeeperTexts', 'index.db']);
end;

function IsBeeperWindowMetadata(const aFileName, aAppUserModelID: string): Boolean;
begin
  Result := SameText(ExtractFileName(aFileName), cBeeperExeName) or
    SameText(Trim(aAppUserModelID), cBeeperAppUserModelID);
end;

function TryExtractXmlAttributeValue(const aXml, aTagName, aAttrName: string; out aValue: string): Boolean;
var
  lAttrPos: Integer;
  lEndQuote: Integer;
  lLowerXml: string;
  lQuoteChar: Char;
  lSearchIndex: Integer;
  lTagEnd: Integer;
  lTagStart: Integer;
  lValueStart: Integer;
begin
  Result := False;
  aValue := '';
  if aXml = '' then
    Exit;

  lLowerXml := aXml.ToLower;
  lTagStart := Pos('<' + aTagName.ToLower, lLowerXml);
  if lTagStart <= 0 then
    Exit;

  lTagEnd := PosEx('>', lLowerXml, lTagStart);
  if lTagEnd <= 0 then
    Exit;

  lSearchIndex := lTagStart + Length(aTagName) + 1;
  while lSearchIndex < lTagEnd do
  begin
    lAttrPos := PosEx(aAttrName.ToLower, lLowerXml, lSearchIndex);
    if (lAttrPos <= 0) or (lAttrPos >= lTagEnd) then
      Exit;

    // Require whitespace before the attribute name so partial suffix matches do not pass.
    if (lAttrPos > 1) and (not CharInSet(lLowerXml[lAttrPos - 1], [' ', #9, #10, #13])) then
    begin
      lSearchIndex := lAttrPos + Length(aAttrName);
      Continue;
    end;

    lValueStart := lAttrPos + Length(aAttrName);
    while (lValueStart < lTagEnd) and CharInSet(lLowerXml[lValueStart], [' ', #9, #10, #13]) do
      Inc(lValueStart);
    if (lValueStart >= lTagEnd) or (lLowerXml[lValueStart] <> '=') then
    begin
      lSearchIndex := lValueStart;
      Continue;
    end;

    Inc(lValueStart);
    while (lValueStart < lTagEnd) and CharInSet(lLowerXml[lValueStart], [' ', #9, #10, #13]) do
      Inc(lValueStart);
    if (lValueStart >= lTagEnd) or (not CharInSet(aXml[lValueStart], ['"', ''''])) then
      Exit;

    lQuoteChar := aXml[lValueStart];
    Inc(lValueStart);
    lEndQuote := PosEx(lQuoteChar, aXml, lValueStart);
    if (lEndQuote <= 0) or (lEndQuote > lTagEnd) then
      Exit;

    aValue := Trim(Copy(aXml, lValueStart, lEndQuote - lValueStart));
    Exit(True);
  end;
end;

function HasUnreadWpnBadgePayload(const aPayload: string): Boolean;
var
  lNumericValue: Integer;
  lValue: string;
begin
  Result := False;
  if not TryExtractXmlAttributeValue(aPayload, 'badge', 'value', lValue) then
    Exit;
  if lValue = '' then
    Exit;

  if TryStrToInt(lValue, lNumericValue) then
    Exit(lNumericValue > 0);

  Result := MatchText(lValue, ['alert', 'activity', 'newMessage', 'attention']);
end;

function LoadWpnUnreadBadges(const aDatabasePath: string; aTarget: TDictionary<string, Boolean>): Boolean;
const
  cQuerySql = 'SELECT h.PrimaryId, n.Payload FROM Notification n ' +
    'JOIN NotificationHandler h ON h.RecordId = n.HandlerId ' +
    'WHERE n.Type = ''badge''';
var
  lDb: Pointer;
  lPathUtf8: UTF8String;
  lPayload: string;
  lPrimaryId: string;
  lSqlUtf8: UTF8String;
  lStepResult: Integer;
  lStmt: Pointer;
begin
  Result := False;
  if Assigned(aTarget) then
    aTarget.Clear;
  if (not Assigned(aTarget)) or (aDatabasePath = '') or (not TFile.Exists(aDatabasePath)) then
    Exit;
  if not EnsureSqliteApiLoaded then
    Exit;

  lDb := nil;
  lPathUtf8 := UTF8Encode(aDatabasePath);
  if gSqliteApi.OpenV2(PAnsiChar(lPathUtf8), lDb, cSqliteOpenReadOnly or cSqliteOpenNoMutex, nil) <> cSqliteOk then
  begin
    if Assigned(lDb) then
      gSqliteApi.CloseV2(lDb);
    Exit;
  end;

  try
    if Assigned(gSqliteApi.BusyTimeout) then
      gSqliteApi.BusyTimeout(lDb, cSqliteBusyTimeoutMs);

    lStmt := nil;
    lSqlUtf8 := UTF8Encode(cQuerySql);
    if gSqliteApi.PrepareV2(lDb, PAnsiChar(lSqlUtf8), Length(lSqlUtf8), lStmt, nil) <> cSqliteOk then
      Exit;

    try
      repeat
        lStepResult := gSqliteApi.Step(lStmt);
        if lStepResult = cSqliteRow then
        begin
          lPrimaryId := Trim(ReadSqliteColumnUtf8(lStmt, 0));
          lPayload := ReadSqliteColumnUtf8(lStmt, 1);
          if (lPrimaryId <> '') and HasUnreadWpnBadgePayload(lPayload) then
            aTarget.AddOrSetValue(lPrimaryId, True);
        end;
      until lStepResult <> cSqliteRow;
      Result := (lStepResult = cSqliteDone);
    finally
      gSqliteApi.Finalize(lStmt);
    end;
  finally
    gSqliteApi.CloseV2(lDb);
  end;
end;

function TryGetJsonBool(const aObj: TJSONObject; const aName: string; out aValue: Boolean): Boolean;
var
  lVal: TJSONValue;
begin
  Result := False;
  aValue := False;
  if not Assigned(aObj) then
    Exit;

  lVal := aObj.Values[aName];
  if lVal is TJSONBool then
  begin
    aValue := TJSONBool(lVal).AsBoolean;
    Exit(True);
  end;
end;

function TryGetJsonInt64(const aObj: TJSONObject; const aName: string; out aValue: Int64): Boolean;
var
  lDoubleValue: Double;
  lVal: TJSONValue;
begin
  Result := False;
  aValue := 0;
  if not Assigned(aObj) then
    Exit;

  lVal := aObj.Values[aName];
  if lVal is TJSONNumber then
  begin
    if TryStrToInt64(TJSONNumber(lVal).ToString, aValue) then
      Exit(True);
    lDoubleValue := TJSONNumber(lVal).AsDouble;
    aValue := Trunc(lDoubleValue);
    Exit(True);
  end;
  if lVal is TJSONString then
    Exit(TryStrToInt64(Trim(TJSONString(lVal).Value), aValue));
end;

function TryGetJsonString(const aObj: TJSONObject; const aName: string; out aValue: string): Boolean;
var
  lVal: TJSONValue;
begin
  Result := False;
  aValue := '';
  if not Assigned(aObj) then
    Exit;

  lVal := aObj.Values[aName];
  if lVal is TJSONString then
  begin
    aValue := TJSONString(lVal).Value;
    Exit(True);
  end;
end;

function TryGetJsonObject(const aObj: TJSONObject; const aName: string; out aChild: TJSONObject): Boolean;
var
  lVal: TJSONValue;
begin
  Result := False;
  aChild := nil;
  if not Assigned(aObj) then
    Exit;

  lVal := aObj.Values[aName];
  if lVal is TJSONObject then
  begin
    aChild := TJSONObject(lVal);
    Exit(True);
  end;
end;

function IsBeeperMutedUntilActive(const aObj: TJSONObject; const aNowUnixMs: Int64): Boolean;
var
  lMutedUntilMs: Int64;
  lMutedUntilText: string;
begin
  Result := False;
  if not Assigned(aObj) then
    Exit;

  if TryGetJsonString(aObj, 'mutedUntil', lMutedUntilText) then
  begin
    lMutedUntilText := Trim(lMutedUntilText);
    if SameText(lMutedUntilText, 'forever') then
      Exit(True);
    if TryStrToInt64(lMutedUntilText, lMutedUntilMs) and (lMutedUntilMs > aNowUnixMs) then
      Exit(True);
  end else if TryGetJsonInt64(aObj, 'mutedUntil', lMutedUntilMs) then
  begin
    if lMutedUntilMs > aNowUnixMs then
      Exit(True);
  end;
end;

function GetNowUnixMilliseconds: Int64;
begin
  Result := DateTimeToUnix(TTimeZone.Local.ToUniversalTime(Now), False) * 1000;
end;

function IsBeeperThreadUnread(
  const aThreadId: string;
  const aThreadJson: string;
  const aTimestampMs: Int64;
  const aNowUnixMs: Int64;
  const aMutedRoomIds: THashSet<string>;
  const aHiddenThreadIds: THashSet<string>): Boolean;
var
  g: TGarbos;
  lArchiveOrder: Int64;
  lArchiveTs: Int64;
  lArchiveUptoText: string;
  lBridgeObj: TJSONObject;
  lChannelObj: TJSONObject;
  lEffectiveTs: Int64;
  lExtraObj: TJSONObject;
  lHasUnread: Boolean;
  lIsLowPriority: Boolean;
  lIsMarkedUnread: Boolean;
  lIsMessageRequest: Boolean;
  lIsPinned: Boolean;
  lIsReadOnly: Boolean;
  lIsUnread: Boolean;
  lLastMessageObj: TJSONObject;
  lLastSortKey: Int64;
  lMarkedUnreadAt: Int64;
  lMuted: Boolean;
  lNowMs: Int64;
  lParsed: TJSONValue;
  lRootObj: TJSONObject;
  lRootTimestamp: Int64;
  lSnoozeObj: TJSONObject;
  lSnoozeUntilMs: Int64;
  lTagsObj: TJSONObject;
  lUnreadCount: Int64;
  lUnreadMentionsCount: Int64;
begin
  Result := False;
  if (aThreadId = '') or (aThreadJson = '') then
    Exit;
  // Built-in Beeper announcements/tips are not user chat messages.
  if SameText(aThreadId, '!updates:beeper.local') or SameText(aThreadId, '!tips:beeper.local') then
    Exit;
  if Assigned(aHiddenThreadIds) and aHiddenThreadIds.Contains(aThreadId) then
    Exit;

  g := Default(TGarbos);
  lParsed := TJSONObject.ParseJSONValue(aThreadJson);
  if not (lParsed is TJSONObject) then
  begin
    lParsed.Free;
    Exit;
  end;
  GC(lParsed, g);
  lRootObj := TJSONObject(lParsed);

  if TryGetJsonBool(lRootObj, 'isReadOnly', lIsReadOnly) and lIsReadOnly then
    Exit;

  lIsUnread := False;
  TryGetJsonBool(lRootObj, 'isUnread', lIsUnread);
  lIsMarkedUnread := False;
  TryGetJsonBool(lRootObj, 'isMarkedUnread', lIsMarkedUnread);
  lUnreadCount := 0;
  TryGetJsonInt64(lRootObj, 'unreadCount', lUnreadCount);

  lHasUnread := lIsUnread or lIsMarkedUnread or (lUnreadCount > 0);
  if not lHasUnread then
    Exit;

  if TryGetJsonBool(lRootObj, 'isLowPriority', lIsLowPriority) and lIsLowPriority then
    Exit;

  lNowMs := aNowUnixMs;
  if lNowMs <= 0 then
    lNowMs := GetNowUnixMilliseconds;

  lExtraObj := nil;
  TryGetJsonObject(lRootObj, 'extra', lExtraObj);

  lIsPinned := False;
  TryGetJsonBool(lRootObj, 'isPinned', lIsPinned);

  if Assigned(lExtraObj) then
  begin
    if TryGetJsonObject(lExtraObj, 'tags', lTagsObj) then
    begin
      if Assigned(lTagsObj.Values['m.lowpriority']) then
        Exit;
      if Assigned(lTagsObj.Values['m.favourite']) then
        lIsPinned := True;
    end;

    if TryGetJsonObject(lExtraObj, 'bridge', lBridgeObj) and
      TryGetJsonObject(lBridgeObj, 'channel', lChannelObj) and
      TryGetJsonBool(lChannelObj, 'com.beeper.message_request', lIsMessageRequest) and
      lIsMessageRequest then
      Exit;

    if TryGetJsonObject(lExtraObj, 'snooze', lSnoozeObj) and
      TryGetJsonInt64(lSnoozeObj, 'snoozeUntilMs', lSnoozeUntilMs) and
      (lSnoozeUntilMs > lNowMs) then
      Exit;
  end;

  lUnreadMentionsCount := 0;
  TryGetJsonInt64(lRootObj, 'unreadMentionsCount', lUnreadMentionsCount);

  lMuted := (Assigned(aMutedRoomIds) and aMutedRoomIds.Contains(aThreadId)) or
    IsBeeperMutedUntilActive(lRootObj, lNowMs) or
    IsBeeperMutedUntilActive(lExtraObj, lNowMs);
  if lMuted and (lUnreadMentionsCount <= 0) then
    Exit;

  if (not lIsPinned) and Assigned(lExtraObj) then
  begin
    if TryGetJsonInt64(lExtraObj, 'isArchivedUpToOrder', lArchiveOrder) and
      TryGetJsonObject(lRootObj, 'partialLastMessage', lLastMessageObj) and
      TryGetJsonInt64(lLastMessageObj, 'sortKey', lLastSortKey) and
      (lArchiveOrder >= lLastSortKey) then
      Exit;

    if TryGetJsonString(lExtraObj, 'isArchivedUpto', lArchiveUptoText) and
      StartsText('ts', lArchiveUptoText) and
      TryStrToInt64(Copy(lArchiveUptoText, 3, MaxInt), lArchiveTs) and
      (lArchiveTs > 0) then
    begin
      lEffectiveTs := aTimestampMs;
      if (lEffectiveTs <= 0) and TryGetJsonInt64(lRootObj, 'timestamp', lRootTimestamp) then
        lEffectiveTs := lRootTimestamp;
      if TryGetJsonInt64(lExtraObj, 'markedUnreadUpdatedAt', lMarkedUnreadAt) and
        (lMarkedUnreadAt > lEffectiveTs) then
        lEffectiveTs := lMarkedUnreadAt;

      // Beeper archive-as-unread sets isArchivedUpto >= max(timestamp, markedUnreadUpdatedAt).
      if (lArchiveTs >= lEffectiveTs) and (lArchiveTs <= lNowMs) then
        Exit;
    end;
  end;

  Result := True;
end;

procedure LoadBeeperMutedRooms(aDb: Pointer; aMutedRoomIds: THashSet<string>);
const
  cQuerySql = 'SELECT CAST(value AS TEXT) FROM key_values WHERE key = ''ad:com.beeper.muted''';
var
  g: TGarbos;
  lArray: TJSONArray;
  lItem: TJSONValue;
  lJsonText: string;
  lParsed: TJSONValue;
  lRoomIdsVal: TJSONValue;
  lSqlUtf8: UTF8String;
  lStmt: Pointer;
begin
  lStmt := nil;
  lSqlUtf8 := UTF8Encode(cQuerySql);
  if gSqliteApi.PrepareV2(aDb, PAnsiChar(lSqlUtf8), Length(lSqlUtf8), lStmt, nil) <> cSqliteOk then
    Exit;

  try
    if gSqliteApi.Step(lStmt) <> cSqliteRow then
      Exit;

    lJsonText := ReadSqliteColumnUtf8(lStmt, 0);
    if lJsonText = '' then
      Exit;

    g := Default(TGarbos);
    lParsed := TJSONObject.ParseJSONValue(lJsonText);
    if not (lParsed is TJSONObject) then
    begin
      lParsed.Free;
      Exit;
    end;
    GC(lParsed, g);

    lRoomIdsVal := TJSONObject(lParsed).Values['room_ids'];
    if lRoomIdsVal is TJSONArray then
    begin
      lArray := TJSONArray(lRoomIdsVal);
      for lItem in lArray do
        if (lItem is TJSONString) and (TJSONString(lItem).Value <> '') then
          aMutedRoomIds.Add(TJSONString(lItem).Value);
    end;
  finally
    gSqliteApi.Finalize(lStmt);
  end;
end;

procedure LoadBeeperHiddenAndSnoozedThreads(aDb: Pointer; const aNowUnixMs: Int64; aHiddenThreadIds: THashSet<string>);
const
  cQuerySql = 'SELECT threadID, props FROM thread_props';
var
  g: TGarbos;
  lIsHidden: Boolean;
  lParsed: TJSONValue;
  lPropsJson: string;
  lSnoozeObj: TJSONObject;
  lSnoozeUntilMs: Int64;
  lSqlUtf8: UTF8String;
  lStepResult: Integer;
  lStmt: Pointer;
  lThreadId: string;
begin
  lStmt := nil;
  lSqlUtf8 := UTF8Encode(cQuerySql);
  if gSqliteApi.PrepareV2(aDb, PAnsiChar(lSqlUtf8), Length(lSqlUtf8), lStmt, nil) <> cSqliteOk then
    Exit;

  try
    repeat
      lStepResult := gSqliteApi.Step(lStmt);
      if lStepResult <> cSqliteRow then
        Break;

      lThreadId := ReadSqliteColumnUtf8(lStmt, 0);
      lPropsJson := ReadSqliteColumnUtf8(lStmt, 1);
      if (lThreadId = '') or (lPropsJson = '') or (lPropsJson = '{}') then
        Continue;

      g := Default(TGarbos);
      lParsed := TJSONObject.ParseJSONValue(lPropsJson);
      if not (lParsed is TJSONObject) then
      begin
        lParsed.Free;
        Continue;
      end;
      GC(lParsed, g);

      if TryGetJsonBool(TJSONObject(lParsed), 'isHidden', lIsHidden) and lIsHidden then
        aHiddenThreadIds.Add(lThreadId)
      else if TryGetJsonObject(TJSONObject(lParsed), 'snooze', lSnoozeObj) and
        TryGetJsonInt64(lSnoozeObj, 'snoozeUntilMs', lSnoozeUntilMs) and
        (lSnoozeUntilMs > aNowUnixMs) then
        aHiddenThreadIds.Add(lThreadId);
    until False;
  finally
    gSqliteApi.Finalize(lStmt);
  end;
end;

function HasBeeperUnreadMessages(const aDatabasePath: string; const aNowUnixMs: Int64): Boolean;
const
  cThreadsSql = 'SELECT threadID, thread, COALESCE(timestamp, 0) FROM threads WHERE COALESCE(is_label, 0) = 0';
var
  g: TGarbos;
  lDb: Pointer;
  lHiddenThreadIds: THashSet<string>;
  lMutedRoomIds: THashSet<string>;
  lNowMs: Int64;
  lPathUtf8: UTF8String;
  lSqlUtf8: UTF8String;
  lStepResult: Integer;
  lStmt: Pointer;
  lThreadId: string;
  lThreadJson: string;
  lTimestampMs: Int64;
begin
  Result := False;
  if (aDatabasePath = '') or (not TFile.Exists(aDatabasePath)) then
    Exit;
  if not EnsureSqliteApiLoaded then
    Exit;

  lDb := nil;
  lPathUtf8 := UTF8Encode(aDatabasePath);
  if gSqliteApi.OpenV2(PAnsiChar(lPathUtf8), lDb, cSqliteOpenReadOnly or cSqliteOpenNoMutex, nil) <> cSqliteOk then
  begin
    if Assigned(lDb) then
      gSqliteApi.CloseV2(lDb);
    Exit;
  end;

  try
    if Assigned(gSqliteApi.BusyTimeout) then
      gSqliteApi.BusyTimeout(lDb, cSqliteBusyTimeoutMs);

    lNowMs := aNowUnixMs;
    if lNowMs <= 0 then
      lNowMs := GetNowUnixMilliseconds;

    g := Default(TGarbos);
    GC(lMutedRoomIds, THashSet<string>.Create(TFastCaseAwareComparer.Ordinal), g);
    GC(lHiddenThreadIds, THashSet<string>.Create(TFastCaseAwareComparer.Ordinal), g);

    LoadBeeperMutedRooms(lDb, lMutedRoomIds);
    LoadBeeperHiddenAndSnoozedThreads(lDb, lNowMs, lHiddenThreadIds);

    lStmt := nil;
    lSqlUtf8 := UTF8Encode(cThreadsSql);
    if gSqliteApi.PrepareV2(lDb, PAnsiChar(lSqlUtf8), Length(lSqlUtf8), lStmt, nil) <> cSqliteOk then
      Exit;

    try
      repeat
        lStepResult := gSqliteApi.Step(lStmt);
        if lStepResult <> cSqliteRow then
          Break;

        lThreadId := ReadSqliteColumnUtf8(lStmt, 0);
        lThreadJson := ReadSqliteColumnUtf8(lStmt, 1);
        lTimestampMs := gSqliteApi.ColumnInt64(lStmt, 2);

        if IsBeeperThreadUnread(lThreadId, lThreadJson, lTimestampMs, lNowMs, lMutedRoomIds, lHiddenThreadIds) then
          Exit(True);
      until False;
    finally
      gSqliteApi.Finalize(lStmt);
    end;
  finally
    gSqliteApi.CloseV2(lDb);
  end;
end;

procedure ExecSelfTestSql(aDb: Pointer; const aSql: string);
var
  lErrMsg: PAnsiChar;
  lErrText: string;
  lRc: Integer;
  lSqlUtf8: UTF8String;
begin
  if not Assigned(gSqliteApi.Exec) then
    raise Exception.Create('sqlite3_exec unavailable');

  lErrMsg := nil;
  lSqlUtf8 := UTF8Encode(aSql);
  lRc := gSqliteApi.Exec(aDb, PAnsiChar(lSqlUtf8), nil, nil, @lErrMsg);
  if lRc <> cSqliteOk then
  begin
    lErrText := '';
    if Assigned(lErrMsg) then
    begin
      lErrText := UTF8ToString(lErrMsg);
      if Assigned(gSqliteApi.FreeMem) then
        gSqliteApi.FreeMem(lErrMsg);
    end;
    raise Exception.CreateFmt('SQLite self-test error %d: %s', [lRc, lErrText]);
  end;
end;

function RunWpnBadgeSelfTest(const aTempDir: string): string;
var
  g: TGarbos;
  lBadges: TDictionary<string, Boolean>;
  lDb: Pointer;
  lDbPath: string;
  lPathUtf8: UTF8String;
begin
  Result := '';
  if not HasUnreadWpnBadgePayload('<badge value="1"/>') then
    Exit('badge value="1" must be unread');
  if not HasUnreadWpnBadgePayload('<badge value="99"/>') then
    Exit('badge value="99" must be unread');
  if not HasUnreadWpnBadgePayload('<badge value="alert"/>') then
    Exit('badge value="alert" must be unread');
  if not HasUnreadWpnBadgePayload('<badge value=''newMessage''/>') then
    Exit('badge value=''newMessage'' must be unread');
  if HasUnreadWpnBadgePayload('<badge value="0"/>') then
    Exit('badge value="0" must not be unread');
  if HasUnreadWpnBadgePayload('<badge value="none"/>') then
    Exit('badge value="none" must not be unread');
  if HasUnreadWpnBadgePayload('<badge value="available"/>') then
    Exit('badge value="available" must not be unread');
  if HasUnreadWpnBadgePayload('<toast><text>1</text></toast>') then
    Exit('non-badge XML must not be unread');

  if not EnsureSqliteApiLoaded then
    Exit('sqlite3.dll could not be loaded');

  g := Default(TGarbos);
  GC(lBadges, TDictionary<string, Boolean>.Create(TFastCaseAwareComparer.OrdinalIgnoreCase), g);

  if LoadWpnUnreadBadges(TPath.Combine(aTempDir, 'missing.db'), lBadges) then
    Exit('missing WPN DB must return False');

  lDbPath := TPath.Combine(aTempDir, 'wpndatabase.db');
  lDb := nil;
  lPathUtf8 := UTF8Encode(lDbPath);
  if gSqliteApi.OpenV2(PAnsiChar(lPathUtf8), lDb,
    cSqliteOpenReadWrite or cSqliteOpenCreate, nil) <> cSqliteOk then
    Exit('failed to create temp WPN DB');

  try
    ExecSelfTestSql(lDb,
      'PRAGMA journal_mode=WAL;' +
      'CREATE TABLE NotificationHandler (RecordId INTEGER PRIMARY KEY, PrimaryId TEXT);' +
      'CREATE TABLE Notification (Id INTEGER PRIMARY KEY, HandlerId INTEGER, Type TEXT, Payload BLOB);' +
      'INSERT INTO NotificationHandler VALUES (1, ''teams.microsoft.com-EC3AC78B_sgbv0bttxw9p2!App'');' +
      'INSERT INTO NotificationHandler VALUES (2, ''messages.google.com-C289C013_2b6zn51gm2mke!App'');' +
      'INSERT INTO NotificationHandler VALUES (3, ''MSTeams_8wekyb3d8bbwe!MSTeams'');' +
      'INSERT INTO Notification VALUES (10, 1, ''badge'', CAST(''<badge value="3"/>'' AS BLOB));' +
      'INSERT INTO Notification VALUES (11, 2, ''badge'', CAST(''<badge value="alert"/>'' AS BLOB));' +
      'INSERT INTO Notification VALUES (12, 3, ''badge'', CAST(''<badge value="0"/>'' AS BLOB));' +
      'INSERT INTO Notification VALUES (13, 3, ''toast'', CAST(''<toast><text>old</text></toast>'' AS BLOB));');

    if not LoadWpnUnreadBadges(lDbPath, lBadges) then
      Exit('LoadWpnUnreadBadges failed on temp WPN WAL DB');
    if not lBadges.ContainsKey('TEAMS.MICROSOFT.COM-EC3AC78B_SGBV0BTTXW9P2!APP') then
      Exit('OEC Teams PWA badge must be detected case-insensitively');
    if not lBadges.ContainsKey('messages.google.com-C289C013_2b6zn51gm2mke!App') then
      Exit('Google Messages PWA alert badge must be detected');
    if lBadges.ContainsKey('MSTeams_8wekyb3d8bbwe!MSTeams') then
      Exit('zero badge + toast must not report unread');

    ExecSelfTestSql(lDb, 'DELETE FROM Notification WHERE Id = 10;');
    if not LoadWpnUnreadBadges(lDbPath, lBadges) then
      Exit('LoadWpnUnreadBadges failed after clearing badge');
    if lBadges.ContainsKey('teams.microsoft.com-EC3AC78B_sgbv0bttxw9p2!App') then
      Exit('cleared OEC Teams badge must no longer report unread');
  finally
    gSqliteApi.CloseV2(lDb);
  end;
end;

function RunBeeperUnreadSelfTest(const aTempDir: string): string;
const
  cNowMs = 1796210000000;
var
  lDb: Pointer;
  lDbPath: string;
  lPathUtf8: UTF8String;
begin
  Result := '';
  if not IsBeeperWindowMetadata('C:\Users\pawel\AppData\Local\Programs\BeeperTexts\Beeper.exe', '') then
    Exit('Beeper.exe must match Beeper window metadata');
  if not IsBeeperWindowMetadata('C:\Other\app.exe', 'com.automattic.beeper.desktop') then
    Exit('Beeper AppUserModelID must match Beeper window metadata');
  if IsBeeperWindowMetadata('C:\Windows\notepad.exe', 'Microsoft.Notepad') then
    Exit('unrelated app must not match Beeper window metadata');

  if HasBeeperUnreadMessages(TPath.Combine(aTempDir, 'missing-beeper.db'), cNowMs) then
    Exit('missing Beeper DB must fail open as False');

  lDbPath := TPath.Combine(aTempDir, 'beeper-index.db');
  lDb := nil;
  lPathUtf8 := UTF8Encode(lDbPath);
  if gSqliteApi.OpenV2(PAnsiChar(lPathUtf8), lDb,
    cSqliteOpenReadWrite or cSqliteOpenCreate, nil) <> cSqliteOk then
    Exit('failed to create temp Beeper DB');

  try
    ExecSelfTestSql(lDb,
      'PRAGMA journal_mode=WAL;' +
      'CREATE TABLE threads (threadID TEXT PRIMARY KEY, accountID TEXT, thread TEXT, timestamp INTEGER, is_label INTEGER);' +
      'CREATE TABLE thread_props (accountID TEXT, threadID TEXT, props TEXT);' +
      'CREATE TABLE key_values (key TEXT PRIMARY KEY, value TEXT);' +
      'INSERT INTO key_values VALUES (''ad:com.beeper.muted'', ''{"room_ids":["!muted:beeper.local"]}'');' +
      'INSERT INTO thread_props VALUES (''acc'', ''!hidden:beeper.local'', ''{"isHidden":true}'');' +
      'INSERT INTO threads VALUES (''!updates:beeper.local'', ''hungryserv'', ''{"isReadOnly":true,"unreadCount":4}'', 1790973884129, 0);' +
      'INSERT INTO threads VALUES (''!archived:beeper.local'', ''acc'', ''{"isMarkedUnread":true,"unreadCount":1,"extra":{"isArchivedUpto":"ts1792948960700","markedUnreadUpdatedAt":1792948960700}}'', 1770247780968, 0);' +
      'INSERT INTO threads VALUES (''!request:beeper.local'', ''acc'', ''{"unreadCount":2,"extra":{"bridge":{"channel":{"com.beeper.message_request":true}}}}'', 1796050268000, 0);' +
      'INSERT INTO threads VALUES (''!lowprio:beeper.local'', ''acc'', ''{"unreadCount":2,"isLowPriority":true}'', 1796050268000, 0);' +
      'INSERT INTO threads VALUES (''!muted:beeper.local'', ''acc'', ''{"unreadCount":3,"unreadMentionsCount":0}'', 1796050268000, 0);' +
      'INSERT INTO threads VALUES (''!hidden:beeper.local'', ''acc'', ''{"unreadCount":2}'', 1796050268000, 0);' +
      'INSERT INTO threads VALUES (''!label:beeper.local'', ''acc'', ''{"unreadCount":5}'', 1796050268000, 1);');

    if HasBeeperUnreadMessages(lDbPath, cNowMs) then
      Exit('archived/muted/hidden/request/low-priority/system threads must not trigger Beeper unread');

    ExecSelfTestSql(lDb,
      'INSERT INTO threads VALUES (''!inbox-chat:beeper.local'', ''acc'', ' +
      '''{"isUnread":false,"isMarkedUnread":false,"unreadCount":2,"extra":{"tags":{}}}'', 1796050268000, 0);');

    if not HasBeeperUnreadMessages(lDbPath, cNowMs) then
      Exit('active Beeper inbox thread with unreadCount=2 must report unread');

    ExecSelfTestSql(lDb,
      'UPDATE threads SET thread = ''{"isUnread":false,"isMarkedUnread":false,"unreadCount":0,"extra":{"tags":{}}}'' ' +
      'WHERE threadID = ''!inbox-chat:beeper.local'';');

    if HasBeeperUnreadMessages(lDbPath, cNowMs) then
      Exit('read Beeper inbox thread must clear unread state');

    // Archived thread becomes unread again if a newer message arrives after isArchivedUpto.
    ExecSelfTestSql(lDb,
      'UPDATE threads SET timestamp = 1796100000000 WHERE threadID = ''!archived:beeper.local'';');
    if not HasBeeperUnreadMessages(lDbPath, cNowMs) then
      Exit('newer message after isArchivedUpto must unarchive and report unread');
  finally
    gSqliteApi.CloseV2(lDb);
  end;
end;

function RunUnreadSourcesSelfTests(const aArg: string): Integer;
var
  lFailure: string;
  lTempDir: string;
begin
  Result := -1;
  if not SameText(aArg, cUnreadSourcesSelfTestArg) then
    Exit;

  Result := 0;
  lTempDir := TPath.Combine(TPath.GetTempPath, 'ActiveAppView.UnreadSources.' + TPath.GetGUIDFileName);
  TDirectory.CreateDirectory(lTempDir);
  try
    try
      lFailure := RunWpnBadgeSelfTest(lTempDir);
      if lFailure <> '' then
      begin
        Writeln('SELFTEST FAILED: WPN badge: ' + lFailure);
        Exit(1);
      end;

      lFailure := RunBeeperUnreadSelfTest(lTempDir);
      if lFailure <> '' then
      begin
        Writeln('SELFTEST FAILED: Beeper unread: ' + lFailure);
        Exit(1);
      end;

      Writeln('UNREAD SOURCES PASS');
    except
      on lException: Exception do
      begin
        Writeln(Format('SELFTEST FAILED: %s: %s', [lException.ClassName, lException.Message]));
        Result := 1;
      end;
    end;
  finally
    if TDirectory.Exists(lTempDir) then
      TDirectory.Delete(lTempDir, True);
  end;
end;

initialization
  gSqliteLock := TCriticalSection.Create;

finalization
  if gSqliteApi.Handle <> 0 then
  begin
    FreeLibrary(gSqliteApi.Handle);
    gSqliteApi := Default(TSqliteApi);
  end;
  FreeAndNil(gSqliteLock);

end.
