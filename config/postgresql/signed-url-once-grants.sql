-- Apply only for a separately reviewed single-use signed-link runtime role.
-- The role locks a gate slot, advances its occupancy and floor, and stores
-- only link digests and expiries. It cannot change capacities or seed slots.
GRANT USAGE ON SCHEMA public TO framework_signed_url;
GRANT SELECT, UPDATE (occupied, floor_ms) ON public.fw_signed_url_gate TO framework_signed_url;
GRANT SELECT, INSERT, DELETE ON public.fw_signed_url_consumed TO framework_signed_url;
