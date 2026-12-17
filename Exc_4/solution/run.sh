#!/bin/sh
# I want the script to stop if something fails
set -e
# I go to this folder first so I can run it from anywhere
cd "$(dirname "$0")"

# I delete my old containers, the data is still in the volume
docker rm -f orderservice orderdb 2>/dev/null || true

# I start postgres and save the data in my volume orderdata
docker run -d --name orderdb \
  --network host \
  --env-file debug.env \
  -v orderdata:/var/lib/postgresql/18/docker \
  postgres:18

# I wait here because the app crashes if the db is not ready
echo "Waiting for the database ..."
until docker exec orderdb pg_isready -h 127.0.0.1 >/dev/null 2>&1; do
  sleep 1
done

# now I build my image
docker build -t orderservice .

# and I run it with the same env file
docker run -d --name orderservice \
  --network host \
  --env-file debug.env \
  orderservice

echo "Done! Open http://localhost:3000"
