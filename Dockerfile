# Stage 1: Build React + Tailwind frontend
FROM node:22-alpine AS frontend-builder
WORKDIR /app/frontend
COPY frontend/package*.json ./
RUN npm ci
COPY frontend/ ./
RUN npm run build

# Stage 2: Build Go single binary with embedded frontend
FROM golang:1.25-alpine AS go-builder
WORKDIR /app
COPY go.mod go.sum ./
COPY jmgo/go.mod jmgo/go.sum ./jmgo/
RUN go mod download
COPY jmgo/ ./jmgo/
COPY cmd/ ./cmd/
COPY internal/ ./internal/
COPY --from=frontend-builder /app/cmd/jovecomic/dist ./cmd/jovecomic/dist
RUN CGO_ENABLED=0 GOOS=linux go build -ldflags="-s -w" -o /jovecomic ./cmd/jovecomic

# Stage 3: Minimal runtime image
FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata
WORKDIR /app
COPY --from=go-builder /jovecomic /app/jovecomic
COPY docs/THIRD_PARTY_NOTICES.md /app/THIRD_PARTY_NOTICES.md
ENV MANGADL_HOST=0.0.0.0
ENV MANGADL_PORT=5000
EXPOSE 5000
ENTRYPOINT ["/app/jovecomic"]
