CREATE TABLE watch_picks (
    episode_id bigint PRIMARY KEY REFERENCES episodes (id),
    pick_order bigint GENERATED ALWAYS AS IDENTITY
);

ALTER TABLE devices ADD COLUMN watch_downloads bigint[];
