GRANT USAGE ON SCHEMA public TO framework_fixture;
GRANT SELECT, INSERT (fixture_key,title,archived) ON public.fixture_shelves TO framework_fixture;
GRANT SELECT, INSERT (fixture_key,title,shelf_id) ON public.fixture_books TO framework_fixture;
GRANT USAGE ON SEQUENCE public.fixture_shelves_id_seq, public.fixture_books_id_seq TO framework_fixture;
