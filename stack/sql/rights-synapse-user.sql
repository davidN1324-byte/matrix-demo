-- A user's rights in rooms (users.sh user release / purge). Read-only. psql variable: mxid.
-- Output (separator set by users.sh): kind, room_id, name, level. Only rooms where someone is still joined.
--   level   — level in m.room.power_levels above the room's users_default (moderator, administrator);
--   creator — creator of a version 12 room (MSC4289): their rights are not in power_levels and cannot be removed;
--   ban     — banned (a new person with this address cannot enter; informational).
-- Rights are stored per @name address: user purge does not erase them, a new person with the same name would get them.
WITH live AS (
  SELECT DISTINCT room_id FROM local_current_membership WHERE membership = 'join'
), pl AS (
  SELECT c.room_id,
         j.json::jsonb -> 'content' -> 'users' ->> :'mxid' AS lvl,
         coalesce(j.json::jsonb -> 'content' ->> 'users_default', '0') AS def
  FROM current_state_events c JOIN event_json j USING (event_id)
  WHERE c.type = 'm.room.power_levels' AND c.state_key = ''
    AND (j.json::jsonb -> 'content' -> 'users') ? :'mxid'
), cr AS (
  SELECT c.room_id
  FROM current_state_events c JOIN event_json j USING (event_id) JOIN rooms r ON r.room_id = c.room_id
  WHERE c.type = 'm.room.create' AND c.state_key = ''
    AND r.room_version IN ('12', 'org.matrix.hydra.11')
    AND (j.json::jsonb ->> 'sender' = :'mxid'
         OR coalesce(j.json::jsonb -> 'content' -> 'additional_creators', '[]'::jsonb) ? :'mxid')
)
SELECT 'creator', cr.room_id, coalesce(s.name, ''), '-'
FROM cr JOIN live USING (room_id) LEFT JOIN room_stats_state s USING (room_id)
UNION ALL
SELECT 'level', pl.room_id, coalesce(s.name, ''), pl.lvl
FROM pl JOIN live USING (room_id) LEFT JOIN room_stats_state s USING (room_id)
WHERE CASE WHEN pl.lvl ~ '^-?[0-9]+$' AND pl.def ~ '^-?[0-9]+$' THEN pl.lvl::numeric > pl.def::numeric
           ELSE true END   -- an unparseable value counts as a right (better to demote once too often)
UNION ALL
SELECT 'ban', c.room_id, coalesce(s.name, ''), '-'
FROM current_state_events c JOIN room_memberships m USING (event_id) JOIN live ON live.room_id = c.room_id
LEFT JOIN room_stats_state s ON s.room_id = c.room_id
WHERE c.type = 'm.room.member' AND c.state_key = :'mxid' AND m.membership = 'ban';
