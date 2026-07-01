# Speech Server

Local MLX Audio speech server used by Nuvoread Extension and Handy App.

## Start

```sh
chmod +x ./speech-server.sh
./speech-server.sh
```

The script creates or reuses `.venv`, installs `upstream/mlx-audio`, writes the LaunchAgent at `~/Library/LaunchAgents/com.nuvoread.mlx-audio-server.plist`, and starts the API on:

```text
http://127.0.0.1:9876
```

## Commands

```sh
./speech-server.sh status
./speech-server.sh restart
./speech-server.sh stop
```

## Models

By default, `/v1/models` advertises:

```text
mlx-community/parakeet-tdt-0.6b-v3
mlx-community/Kokoro-82M-bf16
```

Override with:

```sh
NUVOREAD_MODELS="model-a,model-b" ./speech-server.sh restart
```
