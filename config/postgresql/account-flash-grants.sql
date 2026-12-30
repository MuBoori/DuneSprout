-- After the reviewed account flash migration, as the dedicated migration owner.
BEGIN;
GRANT SELECT, INSERT, DELETE ON TABLE public.fw_session_flash TO framework_account;
COMMIT;
