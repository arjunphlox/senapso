-- Sync health of one Senapso store (scripts/sync-health.sh, SyncHealth in SenapsoApp.swift).
-- rows | distinct ids | rows iCloud hasn't got yet | iCloud records whose row is gone
-- (deletes not sent yet) | records waiting to be deleted | last change (UTC)
SELECT
  (SELECT count(*) FROM ZITEM),
  (SELECT count(DISTINCT ZID) FROM ZITEM),
  (SELECT count(*) FROM ZITEM i LEFT JOIN ANSCKRECORDMETADATA m
     ON m.ZENTITYPK = i.Z_PK AND m.ZENTITYID = i.Z_ENT WHERE m.Z_PK IS NULL),
  (SELECT count(*) FROM ANSCKRECORDMETADATA m LEFT JOIN ZITEM i ON m.ZENTITYPK = i.Z_PK
     WHERE m.ZENTITYID = (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = 'Item') AND i.Z_PK IS NULL),
  (SELECT count(*) FROM ANSCKRECORDMETADATA WHERE ZNEEDSCLOUDDELETE = 1),
  (SELECT datetime(max(ZTIMESTAMP) + 978307200, 'unixepoch') FROM ATRANSACTION);
