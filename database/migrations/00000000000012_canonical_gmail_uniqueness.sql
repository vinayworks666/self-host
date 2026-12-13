BEGIN;

CREATE OR REPLACE FUNCTION public.canonicalize_auth_email(p_email text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_trimmed text;
    v_at_pos integer;
    v_local text;
    v_domain text;
BEGIN
    IF p_email IS NULL THEN
        RETURN NULL;
    END IF;

    v_trimmed := lower(btrim(p_email));
    v_at_pos := strpos(v_trimmed, '@');
    IF v_at_pos <= 1 OR v_at_pos = length(v_trimmed) THEN
        RETURN v_trimmed;
    END IF;

    v_local := left(v_trimmed, v_at_pos - 1);
    v_domain := substr(v_trimmed, v_at_pos + 1);

    IF v_domain IN ('gmail.com', 'googlemail.com') THEN
        v_local := split_part(v_local, '+', 1);
        v_local := replace(v_local, '.', '');
        IF v_local = '' THEN
            RETURN v_trimmed;
        END IF;
        v_domain := 'gmail.com';
    END IF;

    RETURN v_local || '@' || v_domain;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_canonical_email_duplicate()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth, extensions, pg_temp
AS $$
DECLARE
    v_canonical text;
BEGIN
    IF NEW.email IS NULL OR NEW.deleted_at IS NOT NULL OR COALESCE(NEW.is_sso_user, false) THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' AND NEW.email IS NOT DISTINCT FROM OLD.email THEN
        RETURN NEW;
    END IF;

    v_canonical := public.canonicalize_auth_email(NEW.email);
    IF v_canonical IS NULL OR v_canonical = '' THEN
        RETURN NEW;
    END IF;

    -- Serialize concurrent signups targeting the same canonical mailbox.
    PERFORM pg_advisory_xact_lock(1937009185, hashtext(v_canonical));

    IF EXISTS (
        SELECT 1
        FROM auth.users AS u
        WHERE u.id IS DISTINCT FROM NEW.id
          AND u.instance_id IS NOT DISTINCT FROM NEW.instance_id
          AND u.email IS NOT NULL
          AND u.deleted_at IS NULL
          AND COALESCE(u.is_sso_user, false) = false
          AND public.canonicalize_auth_email(u.email) = v_canonical
    ) THEN
        RAISE EXCEPTION 'An account with this email address already exists'
            USING ERRCODE = '23505';
    END IF;

    RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.canonicalize_auth_email(text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.prevent_canonical_email_duplicate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS on_auth_user_prevent_canonical_email_duplicate ON auth.users;
CREATE TRIGGER on_auth_user_prevent_canonical_email_duplicate
BEFORE INSERT OR UPDATE OF email ON auth.users
FOR EACH ROW
EXECUTE FUNCTION public.prevent_canonical_email_duplicate();

INSERT INTO nuvio_migrations.schema_migrations (version)
VALUES ('00000000000012')
ON CONFLICT (version) DO NOTHING;

COMMIT;
