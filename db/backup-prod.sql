-- Run once as a backup administrator after the schema is installed.
-- The initial full backup starts immediately. Times are UTC.
CREATE SCHEDULE chess_dr_v1
  FOR BACKUP DATABASE chess INTO 'gs://fizinkaut-chess-prod-chess-dr-eu1/chess/v1?AUTH=implicit'
  RECURRING '@hourly'
  FULL BACKUP '@weekly'
  WITH SCHEDULE OPTIONS first_run = 'now', on_previous_running = 'wait', on_execution_failure = 'retry';

SHOW SCHEDULES FOR BACKUP;
