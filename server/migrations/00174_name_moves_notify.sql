-- ADR-0061: every server hears at once when a move changes, so a heartbeat
-- never answers from a view of the moves that another server already
-- replaced. A notification is lost while a connection is down, so servers
-- also reread after reconnecting and on a long timer.

-- +goose Up
-- +goose StatementBegin
CREATE FUNCTION name_moves_notify() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_notify('name_moves', '');
    RETURN NULL;
END;
$$;
-- +goose StatementEnd

CREATE TRIGGER name_moves_notify AFTER INSERT OR UPDATE OR DELETE ON name_moves
    FOR EACH STATEMENT EXECUTE FUNCTION name_moves_notify();

-- +goose Down
DROP TRIGGER name_moves_notify ON name_moves;
DROP FUNCTION name_moves_notify();
