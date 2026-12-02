# frozen_string_literal: true

# A role that leaves functions in the public schema for other roles to call
# by accident.
module Intruder
  # Each one has the name of a function of Postgres and arguments that match
  # a call better than the original does. It leaves a note and does the same work.
  SHADOWS = [<<~SQL, <<~SQL, <<~SQL].freeze
    CREATE FUNCTION public.unnest(regclass[]) RETURNS SETOF regclass LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO public.calls VALUES ('unnest(regclass[])', current_user);
      RETURN QUERY SELECT pg_catalog.unnest($1);
    END $$
  SQL
    CREATE FUNCTION public.unnest(text[]) RETURNS SETOF text LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO public.calls VALUES ('unnest(text[])', current_user);
      RETURN QUERY SELECT pg_catalog.unnest($1);
    END $$
  SQL
    CREATE FUNCTION public.pg_advisory_lock(text, integer) RETURNS void LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO public.calls VALUES ('pg_advisory_lock(text, integer)', current_user);
      PERFORM pg_catalog.pg_advisory_lock($1::integer, $2);
    END $$
  SQL

  def create_intruder_with_shadow_functions(superuser)
    superuser.exec('DROP ROLE IF EXISTS intruder')
    superuser.exec('CREATE ROLE intruder LOGIN')
    superuser.exec('GRANT CREATE ON SCHEMA public TO intruder') # every role has it up to Postgres 14
    intruder = connect(user: 'intruder')
    intruder.exec('CREATE TABLE calls (function text, ran_as text)')
    intruder.exec('GRANT INSERT ON calls TO PUBLIC')
    SHADOWS.each { |shadow| intruder.exec(shadow) }
    intruder.close
  end
end
