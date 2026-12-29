{pkgs}: let
  # Pin the model independently of nixpkgs and keep it available offline.
  model = pkgs.fetchurl {
    url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3.bin";
    hash = "sha256-ZNGCtEC5jVIDxPm9VBVE2ExgUZbE97hF36EfsjWU0eI=";
  };

  packages = [
    pkgs.whisper-cpp
    (pkgs.writeShellApplication {
      name = "whisper-cpp";
      text = ''
        exec ${pkgs.whisper-cpp}/bin/whisper-cli --model ${model} "$@"
      '';
    })
    (pkgs.writeShellApplication {
      name = "normalize.sh";
      text = ''
        exec ${pkgs.ffmpeg}/bin/ffmpeg -i "$1" -ar 16000 "$2.wav"
      '';
    })
  ];
in {
  inherit packages;

  smokeTest =
    pkgs.runCommand "whisper-smoke-test" {
      nativeBuildInputs = packages ++ [pkgs.ffmpeg pkgs.jq];
    } ''
      ffmpeg -v error -f lavfi -i anullsrc=r=48000:cl=stereo -t 1 "input audio.wav"
      normalize.sh "input audio.wav" "normalized audio"
      test "$(ffprobe -v error -show_entries stream=sample_rate -of csv=p=0 "normalized audio.wav")" = 16000

      # No GPU in the sandbox. Limit the audio context so a one-second fixture doesn't
      # cost a full 30-second encode. The words Whisper guesses for silence can vary.
      whisper-cpp --no-gpu --threads 2 --audio-ctx 128 --output-json --output-file result "normalized audio.wav"
      jq -e --arg model "${model}" '.params.model == $model and (.transcription | type == "array")' result.json
      mkdir "$out"
    '';
}
