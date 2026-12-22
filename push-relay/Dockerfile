FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod *.go ./
RUN go vet ./... && go test ./... && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /push-relay .

FROM scratch
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=build /push-relay /push-relay
USER 65534
EXPOSE 8080
ENTRYPOINT ["/push-relay"]
