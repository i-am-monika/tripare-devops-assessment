-- seed_data.sql
-- Generates 150 hotel_bookings spread across multiple cities, orgs, and
-- statuses, with created_at timestamps spread over the last 90 days so the
-- "last 30 days" filter in the target query has a realistic mix of rows
-- that match and rows that don't. Also seeds booking_events for a subset
-- of bookings.

DO $$
DECLARE
  v_org_ids UUID[] := ARRAY[
    gen_random_uuid(), gen_random_uuid(), gen_random_uuid(),
    gen_random_uuid(), gen_random_uuid()
  ];
  v_cities TEXT[] := ARRAY['delhi', 'mumbai', 'bangalore', 'hyderabad', 'pune'];
  v_statuses TEXT[] := ARRAY['confirmed', 'cancelled', 'completed', 'pending'];
  v_booking_id UUID;
  i INT;
BEGIN
  FOR i IN 1..150 LOOP
    v_booking_id := gen_random_uuid();

    INSERT INTO hotel_bookings (
      id, org_id, hotel_id, city, checkin_date, checkout_date,
      amount, status, created_at
    )
    VALUES (
      v_booking_id,
      v_org_ids[1 + floor(random() * array_length(v_org_ids, 1))::int],
      'hotel_' || (1 + floor(random() * 40))::int,
      v_cities[1 + floor(random() * array_length(v_cities, 1))::int],
      CURRENT_DATE - (floor(random() * 60))::int,
      CURRENT_DATE - (floor(random() * 60))::int + (1 + floor(random() * 5))::int,
      round((cast(random() as numeric) * 45000 + 2000)::numeric, 2),
      v_statuses[1 + floor(random() * array_length(v_statuses, 1))::int],
      now() - (random() * interval '90 days')
    );

    -- ~40% of bookings get 1-3 lifecycle events
    IF random() < 0.4 THEN
      INSERT INTO booking_events (booking_id, event_type, payload, created_at)
      SELECT
        v_booking_id,
        (ARRAY['created', 'payment_captured', 'confirmed_by_hotel', 'cancelled'])[1 + floor(random() * 4)::int],
        jsonb_build_object('source', 'seed_script', 'note', 'auto-generated event'),
        now() - (random() * interval '90 days')
      FROM generate_series(1, 1 + floor(random() * 2)::int);
    END IF;
  END LOOP;
END $$;

-- Guarantee a healthy slice of recent Delhi bookings so the target query
-- returns meaningful, non-trivial results when tested.
INSERT INTO hotel_bookings (org_id, hotel_id, city, checkin_date, checkout_date, amount, status, created_at)
SELECT
  (ARRAY[gen_random_uuid(), gen_random_uuid(), gen_random_uuid()])[1 + floor(random() * 3)::int],
  'hotel_' || (1 + floor(random() * 40))::int,
  'delhi',
  CURRENT_DATE - (floor(random() * 10))::int,
  CURRENT_DATE - (floor(random() * 10))::int + (1 + floor(random() * 3))::int,
  round((cast(random() as numeric) * 30000 + 3000)::numeric, 2),
  (ARRAY['confirmed', 'completed', 'pending'])[1 + floor(random() * 3)::int],
  now() - (random() * interval '25 days')
FROM generate_series(1, 40);
