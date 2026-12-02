-- Turnamen.in Migration: Enforce 1 registration per team_captain account per tournament.
-- Blocks a captain account from registering a second team or re-registering after rejected/withdrawn
-- in the same tournament, while holding the tournament FOR UPDATE lock in register_team_atomic.

CREATE INDEX IF NOT EXISTS idx_registrations_tournament_registered_by
    ON public.registrations(tournament_id, registered_by);

CREATE OR REPLACE FUNCTION private.register_team_atomic(
    p_tournament_id UUID,
    p_team_id UUID,
    p_notes TEXT DEFAULT ''
)
RETURNS SETOF public.registrations
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_auth_uid UUID;
    v_actor RECORD;
    v_tournament public.tournaments%ROWTYPE;
    v_team public.teams%ROWTYPE;
    v_existing public.registrations%ROWTYPE;
    v_result public.registrations%ROWTYPE;
    v_active_count INT := 0;
    v_next_seed INT := 1;
    v_clean_notes TEXT := TRIM(COALESCE(p_notes, ''));
BEGIN
    IF p_tournament_id IS NULL OR p_team_id IS NULL THEN
        RAISE EXCEPTION 'tournament_id dan team_id wajib diisi.' USING ERRCODE = '22023';
    END IF;

    v_auth_uid := (SELECT auth.uid());
    IF v_auth_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan untuk mendaftarkan tim.' USING ERRCODE = '42501';
    END IF;

    SELECT id, role, is_active
    INTO v_actor
    FROM public.profiles
    WHERE auth_user_id = v_auth_uid
    LIMIT 1;

    IF NOT FOUND OR v_actor.is_active IS NOT TRUE THEN
        RAISE EXCEPTION 'Profil pengguna tidak aktif atau tidak ditemukan.' USING ERRCODE = '42501';
    END IF;

    IF v_actor.role NOT IN ('super_admin', 'team_captain') THEN
        RAISE EXCEPTION 'Role pengguna tidak diizinkan mendaftarkan tim.' USING ERRCODE = '42501';
    END IF;

    -- Lock tournament row so concurrent registrations serialize cleanly without deadlocks.
    SELECT *
    INTO v_tournament
    FROM public.tournaments
    WHERE id = p_tournament_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Turnamen tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_tournament.status <> 'open_registration' THEN
        RAISE EXCEPTION 'Pendaftaran ditutup untuk turnamen ini.' USING ERRCODE = 'P0009';
    END IF;

    SELECT *
    INTO v_team
    FROM public.teams
    WHERE id = p_team_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Tim tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_actor.role = 'team_captain' AND v_team.captain_id IS DISTINCT FROM v_actor.id THEN
        RAISE EXCEPTION 'Kapten hanya dapat mendaftarkan tim miliknya sendiri.' USING ERRCODE = '42501';
    END IF;

    IF v_team.game_id IS DISTINCT FROM v_tournament.game_id THEN
        RAISE EXCEPTION 'Game yang dimainkan tim tidak sesuai dengan game turnamen.' USING ERRCODE = '22023';
    END IF;

    SELECT *
    INTO v_existing
    FROM public.registrations r
    WHERE r.tournament_id = p_tournament_id
      AND r.team_id = p_team_id
    FOR UPDATE;

    IF FOUND AND v_existing.status <> 'withdrawn' THEN
        RAISE EXCEPTION 'Tim ini sudah terdaftar pada turnamen tersebut.' USING ERRCODE = 'P0009';
    END IF;

    -- Block any second registration or re-registration by the same captain account in this tournament.
    IF v_actor.role = 'team_captain' AND EXISTS (
        SELECT 1
        FROM public.registrations r
        LEFT JOIN public.teams t ON t.id = r.team_id
        WHERE r.tournament_id = p_tournament_id
          AND (
              r.registered_by = v_actor.id
              OR t.captain_id = v_actor.id
          )
    ) THEN
        RAISE EXCEPTION 'Akun kapten hanya dapat mendaftarkan 1 tim pada turnamen yang sama.' USING ERRCODE = 'P0009';
    END IF;

    SELECT COUNT(*)
    INTO v_active_count
    FROM public.registrations r
    WHERE r.tournament_id = p_tournament_id
      AND r.status IN ('pending', 'approved');

    IF v_active_count >= v_tournament.max_teams THEN
        RAISE EXCEPTION 'Kuota turnamen sudah penuh.' USING ERRCODE = 'P0009';
    END IF;

    SELECT COALESCE(MAX(r.seed_number), 0) + 1
    INTO v_next_seed
    FROM public.registrations r
    WHERE r.tournament_id = p_tournament_id;

    IF v_existing.id IS NOT NULL THEN
        UPDATE public.registrations
        SET registered_by = v_actor.id,
            status = 'pending',
            seed_number = v_next_seed,
            verified_by = NULL,
            verified_at = NULL,
            notes = v_clean_notes,
            registered_at = NOW(),
            updated_at = NOW()
        WHERE id = v_existing.id
        RETURNING * INTO v_result;
    ELSE
        INSERT INTO public.registrations (
            tournament_id,
            team_id,
            registered_by,
            status,
            seed_number,
            notes
        )
        VALUES (
            p_tournament_id,
            p_team_id,
            v_actor.id,
            'pending',
            v_next_seed,
            v_clean_notes
        )
        RETURNING * INTO v_result;
    END IF;

    RETURN NEXT v_result;
END;
$$;

REVOKE ALL ON FUNCTION private.register_team_atomic(UUID, UUID, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.register_team_atomic(UUID, UUID, TEXT) TO authenticated;
