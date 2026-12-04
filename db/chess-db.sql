-- chess-db · CockroachDB · схема и каталог запросов
-- Раздел I — логическая DDL. Раздел II — параметризованные транзакции,
-- выполняемые сервисами. :name — bind-параметр драйвера; комментарии внутри
-- транзакции задают обязательные ветвления, проверки результата и ROLLBACK.
-- Все изменения выполняются в SERIALIZABLE. SQLSTATE 40001 означает повтор
-- всей транзакции в остатке дедлайна. После потери ответа ищут результат
-- по исходному ключу. Подтверждение наружу возможно только после COMMIT.
-- Незавершённые билеты хранятся до завершения, завершённые и их ключи
-- команд доступны как минимум сутки. Повтор JoinTicket поддерживается в
-- пределах этого окна; archived game_log не имеет TTL.

-- I. Размещение и схема
-- Первые байты UUID партии маршрутизируют её в home_region; идентификатор
-- назначает сервер. Начало ключа региональных таблиц задаёт партицию:
-- реплики с правом голоса в трёх независимых зонах этого региона, кворум 2/3.
-- Профили, билеты, claims и реестр расчётов имеют единственного логического
-- владельца по ключу, независимо от региона подключения. Физические SQL-
-- партиции/zone configs и адреса узлов задаются при развёртывании. Отказ
-- региона требует fencing старого владельца перед аннулированием его партий.

CREATE TABLE player (
    player_id UUID PRIMARY KEY,
    rating INT NOT NULL DEFAULT 1500
);
CREATE TABLE ticket (
    ticket_id UUID PRIMARY KEY,
    player_id UUID NOT NULL REFERENCES player,
    request_id UUID NOT NULL, payload_hash BYTES NOT NULL,
    initial_ms INT NOT NULL CHECK (initial_ms > 0),
    increment_ms INT NOT NULL CHECK (increment_ms >= 0),
    rating_at_join INT NOT NULL, enqueued_at TIMESTAMPTZ NOT NULL,
    region_rtts_ms JSONB NOT NULL, -- объект {код региона: измеренный RTT в мс}
    state STRING NOT NULL CHECK (state IN ('QUEUED','MATCHED','CANCELLED','VOID')),
    game_id UUID, home_region STRING, region_epoch INT, matched_at TIMESTAMPTZ,
    seat STRING CHECK (seat IN ('white','black')),
    UNIQUE (player_id, request_id)
);
CREATE INDEX ticket_pool ON ticket
    (initial_ms, increment_ms, rating_at_join, enqueued_at) WHERE state = 'QUEUED';
CREATE INDEX ticket_game ON ticket (home_region,game_id,region_epoch) WHERE game_id IS NOT NULL;
CREATE TABLE active_claim (
    player_id UUID PRIMARY KEY REFERENCES player,
    ticket_id UUID NOT NULL UNIQUE REFERENCES ticket,
    game_id UUID  -- NULL при ожидании; после подбора удерживается до расчёта
);
CREATE TABLE settlement (
    game_id UUID PRIMARY KEY, terminal_seq INT,
    outcome STRING NOT NULL CHECK (outcome IN ('RATED','VOID')),
    result STRING, settled_at TIMESTAMPTZ NOT NULL,
    CHECK ((outcome='RATED' AND terminal_seq IS NOT NULL AND result IS NOT NULL)
        OR (outcome='VOID' AND terminal_seq IS NULL AND result IS NULL))
);
CREATE TABLE region_fence (
    home_region STRING NOT NULL, epoch INT NOT NULL, fenced_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (home_region,epoch)
);

CREATE TABLE games (
    home_region STRING NOT NULL, game_id UUID NOT NULL,
    white_id UUID NOT NULL, black_id UUID NOT NULL CHECK (black_id <> white_id),
    initial_fen STRING NOT NULL, initial_ms INT NOT NULL, increment_ms INT NOT NULL,
    delay_ms INT NOT NULL DEFAULT 0 CHECK (delay_ms >= 0),
    timer_shard INT NOT NULL CHECK (timer_shard BETWEEN 0 AND 63),
    seq INT NOT NULL DEFAULT 0, fen STRING NOT NULL, white_ms INT NOT NULL,
    black_ms INT NOT NULL, result STRING NOT NULL DEFAULT '*'
        CHECK (result IN ('*','1-0','0-1','1/2-1/2')),
    offered_by UUID, started_at_ms INT8 NOT NULL, turn_started_ms INT8 NOT NULL, flag_due_ms INT8,
    -- Позиции для троекратного повторения, включая исходную. Ключ позиции
    -- учитывает право рокировки, взятие на проходе и сторону хода.
    repetition_counts JSONB NOT NULL,
    PRIMARY KEY (home_region, game_id)
);
CREATE INDEX due_flags ON games (home_region, timer_shard, flag_due_ms) WHERE result = '*';
-- Строка game_log одновременно служит архивом позиции, квитанцией повторного
-- запроса и записью outbox. Прав изменения и удаления у сервисов нет.
CREATE TABLE game_log (
    home_region STRING NOT NULL, "gameId" UUID NOT NULL, seq INT NOT NULL CHECK (seq > 0),
    actor_id UUID NOT NULL, request_id UUID NOT NULL, payload_hash BYTES NOT NULL,
    kind STRING NOT NULL CHECK (kind IN ('move','offer_draw','accept_draw','resign','flag')),
    move_uci STRING, committed_at_ms INT8 NOT NULL, position JSONB NOT NULL,
    PRIMARY KEY (home_region, "gameId", seq),
    UNIQUE (home_region, "gameId", actor_id, request_id),
    CHECK ((kind = 'move') = (move_uci IS NOT NULL))
);
-- position = {fen,whiteMs,blackMs,result} после команды; committed_at_ms —
-- монотонная для партии серверная метка применения принятой транзакции.

CREATE TABLE analysis (
    analysis_id UUID PRIMARY KEY, game_id UUID NOT NULL, profile_version STRING NOT NULL,
    requested_at_ms INT8 NOT NULL, ready_at_ms INT8,
    state STRING NOT NULL CHECK (state IN ('QUEUED','RUNNING','READY','FAILED')),
    positions JSONB, failure_code STRING,
    UNIQUE (game_id, profile_version)
);
CREATE TABLE analysis_request (
    player_id UUID NOT NULL, request_id UUID NOT NULL, payload_hash BYTES NOT NULL,
    analysis_id UUID NOT NULL REFERENCES analysis,
    PRIMARY KEY (player_id, request_id)
);
CREATE TABLE analysis_outbox (
    "analysisId" UUID PRIMARY KEY, home_region STRING NOT NULL, game_id UUID NOT NULL,
    profile_version STRING NOT NULL, requested_at_ms INT8 NOT NULL
);

-- II. Каталог запросов

-- 4a ApplyMove · S1 · регион партии. Ключ повтора привязан к ресурсу,
-- субъекту и каноническому телу (expectedSeq, action, аргументы).
BEGIN;
SELECT * FROM games WHERE home_region=:r AND game_id=:game FOR UPDATE;
-- Только участник партии или доверенный обработчик её таймера.
SELECT seq, committed_at_ms, position, payload_hash FROM game_log
 WHERE home_region=:r AND "gameId"=:game AND actor_id=:actor AND request_id=:rid;
-- Есть запись с тем же hash → вернуть прежнюю квитанцию; иной hash → конфликт.
-- Иначе проверить result='*', seq=expectedSeq и права на действие. Под замком
-- шахматный модуль проверяет легальность UCI, мат/пат и правила ничьей.
-- offer_draw не переключает сторону и не продлевает дедлайн хода; для часов
-- фиксируется остаток на committed_at_ms, без новой прибавки или льготы. accept_draw
-- разрешён только сопернику автора действующего предложения. После хода
-- соперника предложение снимается. FEN содержит права рокировки/взятия,
-- счётчик полуходов и сторону хода; repetition_counts обновляется только при ходе.
-- Часы считает сервер по серверной метке приёма, turn_started_ms и прибавке.
-- Льгота ограничена оценкой RTT/2 и серверным cap; клиент не задаёт время.
-- Таймер планируют на максимальный допустимый момент с учётом этого cap;
-- ход и падение флажка сериализуются на той же строке. Таймер восстанавливается
-- по индексу due_flags; запрос flag с идентификатором из (game, seq)
-- ещё раз проверяет seq/дедлайн под замком. После успешного commit ровно один
-- результат; при закончившемся времени результат следует шахматным правилам.
UPDATE games SET seq=seq+1, fen=:new_fen, white_ms=:white_ms, black_ms=:black_ms,
    result=:result, offered_by=:offered_by, turn_started_ms=:turn_started,
    flag_due_ms=:next_due, repetition_counts=:repetitions
 WHERE home_region=:r AND game_id=:game AND seq=:expected AND result='*'
 RETURNING seq;
-- Требуется одна строка. :position и метка совпадают с новым состоянием.
INSERT INTO game_log (home_region,"gameId",seq,actor_id,request_id,payload_hash,
                       kind,move_uci,committed_at_ms,position)
 VALUES (:r,:game,:expected+1,:actor,:rid,:hash,:kind,:uci,:applied_ms,:position);
COMMIT;
-- 4g ScanDueGames · S1 · 64 логических шарда в сумме по всем регионам.
-- Каждые 100 мс владелец шарда читает до 256 дедлайнов внутри региона.
-- У просроченного дедлайна вызывает 4a с expected_seq и системным ключом
-- UUIDv5("flag:<game>:<seq>"); конкурентный ход отменяет устаревший таймер.
SELECT game_id,seq,flag_due_ms FROM games
 WHERE home_region=:r AND timer_shard=:shard AND result='*' AND flag_due_ms<=:now_ms
 ORDER BY flag_due_ms LIMIT 256;

-- 4b JoinTicket · S2. Рейтинг и единственное право на активную заявку
-- находятся в контрольных шардах. Два одновременных join конкурируют по PK.
BEGIN;
SELECT * FROM ticket WHERE player_id=:player AND request_id=:rid;
-- Равный hash → вернуть этот ticket в текущем состоянии; иной → конфликт.
INSERT INTO ticket (ticket_id,player_id,request_id,payload_hash,initial_ms,
    increment_ms,rating_at_join,enqueued_at,region_rtts_ms,state)
 SELECT :ticket,player_id,:rid,:hash,:initial,:inc,rating,now(),:region_rtts,'QUEUED'
 FROM player WHERE player_id=:player;
INSERT INTO active_claim (player_id,ticket_id) VALUES (:player,:ticket);
-- Конфликт чужого active_claim → откат билета и FAILED_PRECONDITION. После
-- гонки по request_id перечитывают победивший билет и сверяют hash.
COMMIT;

-- 4c ReadTicket · S2.
SELECT ticket_id,state,enqueued_at,game_id,home_region,matched_at FROM ticket
 WHERE ticket_id=:ticket AND player_id=:player;

-- 4d CancelTicket · S2.
BEGIN;
SELECT state FROM ticket WHERE ticket_id=:ticket AND player_id=:player FOR UPDATE;
-- CANCELLED → тот же ответ; MATCHED/VOID → конфликт; далее только для QUEUED.
UPDATE ticket SET state='CANCELLED' WHERE ticket_id=:ticket AND state='QUEUED';
DELETE FROM active_claim WHERE player_id=:player AND ticket_id=:ticket AND game_id IS NULL;
COMMIT;

-- 4e ClaimPair · S2. Для билета-инициатора из очереди найти кандидата.
-- Допустимый рейтинг расширяется с длительностью ожидания, границы проверяются
-- для обеих сторон. После блокировки оба билета должны ещё быть QUEUED.
BEGIN;
SELECT ticket_id,player_id,rating_at_join,enqueued_at,region_rtts_ms FROM ticket
 WHERE state='QUEUED' AND ticket_id<>:first AND initial_ms=:initial AND increment_ms=:inc
   AND rating_at_join BETWEEN :lo AND :hi
 ORDER BY enqueued_at, ticket_id LIMIT :candidate_limit;
SELECT * FROM ticket WHERE ticket_id IN (:first,:second) ORDER BY ticket_id FOR UPDATE;
SELECT * FROM active_claim WHERE ticket_id IN (:first,:second) ORDER BY player_id FOR UPDATE;
-- Две разные строки в каждом результате; у обоих claims game_id IS NULL.
-- Пересечь здоровые регионы с RTT обоих билетов; при пустом пересечении
-- оставить билеты в очереди. Минимизировать (модуль разницы RTT, сумма RTT,
-- код региона). Клиентские замеры влияют только на матчмейкинг. Для hash
-- JoinTicket список образцов канонизируется по коду региона. Общие claims и игра
-- фиксируются одной
-- распределённой транзакцией. Повтор использует те же ticket IDs; если они уже
-- сопоставлены друг другу, вернуть записанную пару, иначе перепланировать.
INSERT INTO games (home_region,game_id,white_id,black_id,initial_fen,initial_ms,
    increment_ms,delay_ms,timer_shard,fen,white_ms,black_ms,started_at_ms,turn_started_ms,flag_due_ms,repetition_counts)
 VALUES (:r,:game,:white,:black,:start_fen,:initial,:inc,:delay,:shard,:start_fen,
         :initial,:initial,:start_ms,:start_ms,:first_due,:initial_repetitions);
UPDATE active_claim SET game_id=:game WHERE ticket_id IN (:first,:second) AND game_id IS NULL;
UPDATE ticket SET state='MATCHED',game_id=:game,home_region=:r,region_epoch=:epoch,matched_at=now(),
                  seat=CASE WHEN player_id=:white THEN 'white' ELSE 'black' END
 WHERE ticket_id IN (:first,:second) AND state='QUEUED';
-- Каждая команда UPDATE должна затронуть ровно две строки, иначе ROLLBACK.
COMMIT;

-- 4f SettleGame · S1/S2. Consumer пропускает строки с position.result='*'.
BEGIN;
SELECT outcome FROM settlement WHERE game_id=:game;
-- RATED или VOID → уже обработано. Для нового результата продолжаем.
SELECT player_id,seat,state,region_epoch FROM ticket WHERE home_region=:r AND
    game_id=:game ORDER BY ticket_id FOR UPDATE;
-- Два билета MATCHED → игроки и цвета известны из контрольной области.
-- Подтверждённое терминальное событие из CDC фиксирует terminal_seq и result.
-- При сверке его можно получить также из восстановленной копии game_log.
INSERT INTO settlement VALUES (:game,:terminal_seq,'RATED',:result,now())
 ON CONFLICT (game_id) DO NOTHING RETURNING game_id;
-- Если вставка пуста, предыдущий расчёт уже зафиксирован; завершить без изменений.
SELECT player_id,rating FROM player WHERE player_id IN (:white,:black) ORDER BY player_id FOR UPDATE;
-- Сервис рассчитывает обе новые оценки по одной и той же паре старых оценок.
UPDATE player SET rating=CASE player_id WHEN :white THEN :white_rating ELSE :black_rating END
 WHERE player_id IN (:white,:black);
DELETE FROM active_claim WHERE player_id IN (:white,:black) AND game_id=:game;
COMMIT;
-- Kafka offset подтверждается после commit; повтор доставки не меняет рейтинг.

-- Аварийная ветвь 4f. Она разрешена после fencing всех писателей старого
-- регионального epoch (включая восстановившиеся узлы). Координатор фиксирует
-- доказанный fence в control-группе. До него неопределённые партии ждут.
INSERT INTO region_fence VALUES (:r,:epoch,now()) ON CONFLICT DO NOTHING;
-- Для каждой незавершённой игры старого epoch, по которой в выжившем
-- архиве/журнале нет подтверждённого финала. При наличии подтверждённого
-- финала завершается обычный идемпотентный расчёт. Контрольные билеты
-- содержат обе стороны и позволяют обработать отказ без доступа в регион.
BEGIN;
SELECT fenced_at FROM region_fence WHERE home_region=:r AND epoch=:epoch;
SELECT ticket_id,player_id,state FROM ticket WHERE home_region=:r AND
    region_epoch=:epoch AND game_id=:game ORDER BY ticket_id FOR UPDATE;
-- Нужны подтверждённый fence и два MATCHED. Уже VOID → прежний исход.
INSERT INTO settlement VALUES (:game,NULL,'VOID',NULL,now())
 ON CONFLICT (game_id) DO NOTHING RETURNING game_id;
-- Пустой RETURNING → RATED/VOID уже зафиксирован; завершить без изменений.
UPDATE ticket SET state='VOID' WHERE home_region=:r AND region_epoch=:epoch
    AND game_id=:game AND state='MATCHED';
DELETE FROM active_claim WHERE game_id=:game AND player_id IN (:white,:black);
COMMIT;
-- Игрок видит VOID в ReadTicket и может заново встать в очередь. Его
-- рейтинг не меняется. Фоновая доставка старого результата наблюдает VOID.

-- 5a ReadSnapshot · S1/S3. Один согласованный срез. Регион и principal
-- задаёт шлюз. Сервис сначала подключает буфер живого потока, затем читает
-- этот срез, удаляет дубли по seq и выпускает только последовательные кадры.
BEGIN;
SELECT white_id,black_id,delay_ms,initial_fen,initial_ms,started_at_ms,seq
 FROM games WHERE home_region=:r AND game_id=:game;
-- cutoff_ms = server_now_ms для участника, иначе server_now_ms - delay_ms.
SELECT seq,committed_at_ms,position FROM game_log
 WHERE home_region=:r AND "gameId"=:game AND committed_at_ms<=:cutoff_ms
 ORDER BY seq DESC LIMIT 1;
-- На холодной подписке с задержкой view-service также заполняет приватный
-- буфер записанными, но ещё не опубликованными строками в том же SQL-срезе.
SELECT seq,kind,move_uci,committed_at_ms,position FROM game_log
 WHERE home_region=:r AND "gameId"=:game AND committed_at_ms>:cutoff_ms
   AND committed_at_ms<=:server_now_ms ORDER BY seq;
-- Этот результат не сериализуется в ответе открытия; кадр seq можно
-- отправить только после release_at=committed_at_ms+policy_delay_ms.
-- Пусто → начальная позиция seq=0, initial_ms у обеих сторон, result='*',
-- clockAnchorMs=started_at_ms. Иначе clockAnchorMs=committed_at_ms из среза.
-- Ход часов зрителя привязан к server_now_ms-delay_ms, при финале они стоят.
-- Курсор выше последнего разрешённого seq → INVALID_ARGUMENT. При reconnect
-- возвращается разрешённый актуальный снимок (он заменяет состояние клиента).
-- Зрителю не возвращаются текущее games.fen, финал или часы из будущего.
COMMIT;

-- 5b ReadReplay · S4. Один snapshot. Публичный реплей открывается лишь
-- после задержки показа терминального события. Игроку своей партии — сразу.
BEGIN;
SELECT white_id,black_id,delay_ms,result,seq,initial_fen FROM games
 WHERE home_region=:r AND game_id=:game;
SELECT committed_at_ms FROM game_log WHERE home_region=:r AND "gameId"=:game AND seq=:last_seq;
-- Проверить result <> '*' и terminal_ms <= cutoff_ms; иначе отказ без истории.
SELECT move_uci FROM game_log WHERE home_region=:r AND "gameId"=:game AND kind='move'
 ORDER BY seq;
COMMIT;

-- 5c EnqueueAnalysis · S4. Сервер вычисляет :new_id как UUIDv5 в namespace
-- 1156df64-d9d2-4c36-abfe-fcd3d6370c49 по UTF-8 JSON-паре [gameId,profileVersion]
-- без пробелов, с канонической строкой UUID.
-- Неизменяемый профиль фиксирует версию Stockfish, параметры и глубину.
BEGIN;
SELECT payload_hash,analysis_id FROM analysis_request WHERE player_id=:player AND request_id=:rid;
-- Если найдено — сверить hash и вернуть прежний id либо конфликт.
SELECT white_id,black_id,result FROM games WHERE home_region=:r AND game_id=:game;
-- Заказать анализ может участник завершённой партии. Повтор c другим ключом,
-- в том числе от второго игрока, получает существующий job для той же версии.
INSERT INTO analysis (analysis_id,game_id,profile_version,requested_at_ms,state)
 VALUES (:new_id,:game,:profile,:requested_ms,'QUEUED')
 ON CONFLICT (game_id,profile_version) DO NOTHING RETURNING analysis_id;
-- Только для вставленной строки:
INSERT INTO analysis_outbox VALUES (:new_id,:r,:game,:profile,:requested_ms);
-- В обеих ветках взять канонический id и закрепить за командой клиента.
SELECT analysis_id,state FROM analysis WHERE game_id=:game AND profile_version=:profile;
INSERT INTO analysis_request VALUES (:player,:rid,:hash,:canonical_id);
COMMIT;

-- 5d ReadAnalysis · S4. Права чтения проверяют по политике публикации реплея:
-- для непрошедшего турнирного cutoff наружу не выходят позиции и результат.
BEGIN;
SELECT analysis_id,state,positions,failure_code,game_id,profile_version
 FROM analysis WHERE analysis_id=:aid;
-- :game взят из результата, :r — из префикса game_id.
SELECT g.white_id,g.black_id,g.delay_ms,e.committed_at_ms AS terminal_ms
 FROM games g JOIN game_log e ON (e.home_region,e."gameId",e.seq)=(g.home_region,g.game_id,g.seq)
 WHERE g.home_region=:r AND g.game_id=:game;
COMMIT;

-- 8a LoadGame · S4. Повторный запуск воркера безопасен: при READY/FAILED
-- возвращает сохранённое состояние. RUNNING допускает повтор после сбоя.
BEGIN;
SELECT game_id,profile_version,state FROM analysis WHERE analysis_id=:aid FOR UPDATE;
UPDATE analysis SET state='RUNNING' WHERE analysis_id=:aid AND state='QUEUED';
SELECT initial_fen,result FROM games WHERE home_region=:r AND game_id=:game;
SELECT move_uci FROM game_log WHERE home_region=:r AND "gameId"=:game AND kind='move' ORDER BY seq;
COMMIT;
-- Внутрипроцессный кэш Stockfish: (полная позиция с необходимой историей,
-- profile_version) → оценка. Кэш восполним; его потеря не влияет на корректность.

-- 8b SaveAnalysis · S4. Постоянная ошибка движка даёт FAILED + failure_code;
-- временный сбой оставляет задание для повторной доставки.
UPDATE analysis SET state=:terminal_state,positions=:evaluations,failure_code=:code,
       ready_at_ms=:completed_ms
 WHERE analysis_id=:aid AND state IN ('QUEUED','RUNNING') RETURNING analysis_id;
-- 0 строк → прочитать готовый результат и подтвердить дубликат. Kafka offset
-- подтверждается только после долговечного терминального состояния.

-- 6a GameCommitted · S1/S3. CDC читает только зафиксированные изменения.
-- Ниже два шаблона для региона eu. Такие же задания каждой другой партиции
-- получают её фильтр и её Kafka-соединения администратора с topic_name=game-moves
-- и topic_name=analysis-jobs. Секреты в соединениях, вне схемы.
-- key_column задаёт логический ключ партиционирования; unordered допускает
-- перестановку. view-service буферизует пропуск seq; при разрыве на стороне
-- подписки повторяет 5a и начинает от полного снимка. Первичный ключ события
-- (gameId,seq) и ключ job устраняют дубли при перезапуске CDC.
CREATE CHANGEFEED INTO 'external://game-moves-eu-sink'
 WITH format='json', envelope='bare', key_column='gameId', unordered
 AS SELECT "gameId",seq,kind,move_uci AS "moveUci",
           committed_at_ms AS "committedAtMs",position
    FROM game_log WHERE home_region='eu' AND event_op() <> 'delete';
-- 6b AnalysisRequested · S4.
CREATE CHANGEFEED INTO 'external://analysis-jobs-eu-sink'
 WITH format='json', envelope='bare', key_column='analysisId', unordered
 AS SELECT "analysisId",game_id AS "gameId",
           profile_version AS "profileVersion",requested_at_ms AS "requestedAtMs"
    FROM analysis_outbox WHERE home_region='eu' AND event_op() <> 'delete';
