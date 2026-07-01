# Speech Server

Local MLX Audio speech server used by Nuvoread Extension and Handy App.

## Start

```sh
chmod +x ./speech-server.sh
./speech-server.sh
```

The script creates or reuses `.venv`, installs `upstream/mlx-audio`, writes the LaunchAgent at `~/Library/LaunchAgents/com.nuvoread.mlx-audio-server.plist`, starts the API, and tests one sample request against each speech endpoint.

```text
http://127.0.0.1:9876
```

Startup smoke-test artifacts are written to `~/Library/Logs/Nuvoread/tts-smoke-test.wav` and `~/Library/Logs/Nuvoread/stt-smoke-test.json`.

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

## Idle unload

TTS models are unloaded after 1800 idle seconds by default. STT models stay loaded.

Override with:

```sh
NUVOREAD_IDLE_UNLOAD_SECONDS=0 ./speech-server.sh restart
```
