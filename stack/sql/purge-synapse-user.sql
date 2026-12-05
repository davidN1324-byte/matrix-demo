-- Full deletion of a local Synapse user (users.sh user purge). psql variables: mxid, localpart.
-- Deleted: account, profile, devices and encryption keys, settings, tokens, user directory.
-- Room history (events, membership) stays: old messages are shown from the previous @name.
\set ON_ERROR_STOP 1
BEGIN;
SELECT set_config('purge.mxid', :'mxid', true), set_config('purge.lp', :'localpart', true);
DO $$
DECLARE r record; n bigint; v text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('users','name','m'), ('profiles','user_id','l'), ('profiles','full_user_id','m'),
    ('user_directory','user_id','m'), ('user_directory_search','user_id','m'),
    ('users_in_public_rooms','user_id','m'), ('users_who_share_private_rooms','user_id','m'),
    ('users_who_share_private_rooms','other_user_id','m'),
    ('user_threepids','user_id','m'), ('user_external_ids','user_id','m'),
    ('devices','user_id','m'), ('device_inbox','user_id','m'), ('dehydrated_devices','user_id','m'),
    ('e2e_device_keys_json','user_id','m'), ('e2e_one_time_keys_json','user_id','m'),
    ('e2e_fallback_keys_json','user_id','m'), ('e2e_cross_signing_keys','user_id','m'),
    ('e2e_cross_signing_signatures','user_id','m'), ('e2e_room_keys','user_id','m'),
    ('e2e_room_keys_versions','user_id','m'),
    ('account_data','user_id','m'), ('room_account_data','user_id','m'),
    ('room_tags','user_id','m'), ('room_tags_revisions','user_id','m'),
    ('push_rules','user_name','m'), ('push_rules_enable','user_name','m'), ('push_rules_stream','user_id','m'),
    ('pushers','user_name','m'), ('deleted_pushers','user_id','m'),
    ('user_filters','user_id','l'), ('user_filters','full_user_id','m'),
    ('access_tokens','user_id','m'), ('refresh_tokens','user_id','m'), ('open_id_tokens','user_id','m'),
    ('user_ips','user_id','m'), ('user_daily_visits','user_id','m'), ('user_stats_current','user_id','m'),
    ('erased_users','user_id','m'), ('users_pending_deactivation','user_id','m'),
    ('ignored_users','ignorer_user_id','m'), ('ignored_users','ignored_user_id','m'),
    ('event_push_actions','user_id','m'), ('event_push_actions_staging','user_id','m'),
    ('event_push_summary','user_id','m'), ('account_validity','user_id','m'),
    ('ratelimit_override','user_id','m'), ('delayed_events','user_localpart','l'),
    ('sliding_sync_connections','user_id','m')
  ) AS t(tbl, col, kind)
  LOOP
    IF EXISTS (SELECT 1 FROM information_schema.columns
               WHERE table_schema = 'public' AND table_name = r.tbl AND column_name = r.col) THEN
      v := CASE r.kind WHEN 'm' THEN current_setting('purge.mxid') ELSE current_setting('purge.lp') END;
      EXECUTE format('DELETE FROM %I WHERE %I = $1', r.tbl, r.col) USING v;
      GET DIAGNOSTICS n = ROW_COUNT;
      IF n > 0 THEN RAISE NOTICE 'synapse.%: %', r.tbl, n; END IF;
    END IF;
  END LOOP;
END $$;
COMMIT;
