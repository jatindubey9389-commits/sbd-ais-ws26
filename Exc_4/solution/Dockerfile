# here I build the app
FROM golang:1.27 AS builder
WORKDIR /app
COPY . /app
RUN sh scripts/build-application.sh

# here I only copy the binary, so my image stays small
FROM alpine AS run
COPY --from=builder /app/ordersystem /ordersystem
EXPOSE 3000
CMD ["/ordersystem"]
