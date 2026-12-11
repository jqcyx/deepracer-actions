#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
drfc_dir="$project_dir/.drfc"

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

validate() {
    [[ ${TRAIN_MINUTES:-} =~ ^[1-9][0-9]{1,2}$ ]] && (( TRAIN_MINUTES <= 300 )) ||
        fail 'minutes must be an integer from 10 to 300.'
    [[ ${TRACK_ID:-} =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}$ ]] ||
        fail 'track must be a SimApp world ID using letters, digits, underscores or hyphens.'
    [[ -z ${RESUME_RUN_ID:-} || ${RESUME_RUN_ID} =~ ^[1-9][0-9]{0,19}$ ]] ||
        fail 'resume_run_id must be the numeric GitHub Actions run ID.'
    [[ ${RESUME_ATTEMPT:-} =~ ^[1-9][0-9]{0,8}$ ]] ||
        fail 'resume_attempt must be a positive integer.'

    local file
    for file in hyperparameters.json model_metadata.json; do
        jq -e 'type == "object"' "$project_dir/config/$file" >/dev/null
    done
    python3 -m py_compile "$project_dir/config/reward_function.py"
}

set_drfc_value() {
    # Callers use fixed keys and prevalidated values. Replace the existing assignment.
    sed -i "s|^$2=.*|$2=$3|" "$drfc_dir/$1.env"
}

activate_drfc() {
    # DRfC's wrappers read this optional setting directly under the caller's nounset mode.
    export DR_EXPERIMENT_NAME="${DR_EXPERIMENT_NAME:-}"
    # Upstream activation uses unset optional variables and ends with an interactive-only check.
    set +eu
    set +o pipefail
    source "$drfc_dir/bin/activate.sh"
    set -euo pipefail
    declare -F dr-start-training >/dev/null || fail 'DeepRacer-for-Cloud activation failed.'
}

minio() {
    aws --profile "$DR_LOCAL_S3_PROFILE" --endpoint-url "$DR_LOCAL_S3_ENDPOINT_URL" "$@"
}

build_minio() {
    local version="$1"
    local source_commit='9e49d5e7a648f00e26f2246f4dc28e6b07f8c84a'
    local build_dir="$RUNNER_TEMP/deepracer-minio-build"
    local source_dir="$build_dir/source"
    local image_dir="$build_dir/image"
    mkdir -p "$source_dir" "$image_dir"
    git -C "$source_dir" init --quiet
    git -C "$source_dir" fetch --quiet --depth=1 https://github.com/minio/minio.git "$source_commit"
    git -C "$source_dir" checkout --quiet --detach "$source_commit"
    printf 'Building MinIO %s with its upstream go.sum.\n' "$version"
    (
        cd "$source_dir"
        export GOCACHE="$build_dir/cache" GOMODCACHE="$build_dir/mod"
        export CGO_ENABLED=0
        # Use the upstream checksums and keep verification enabled. Work around intermittent HTTP/2 stream resets.
        export GODEBUG="${GODEBUG:+$GODEBUG,}http2client=0"
        go build -mod=readonly -trimpath -o "$image_dir/minio" .
        go clean -cache -modcache
    )
    docker build --tag "deepracer-local/minio:$version" --file - "$image_dir" <<'DOCKERFILE'
FROM alpine:3.23
COPY minio /usr/local/bin/minio
ENV MINIO_UPDATE=off
ENTRYPOINT ["/usr/local/bin/minio"]
DOCKERFILE
}

install_tunnel() {
    if ! command -v envsubst >/dev/null; then
        sudo apt-get update -qq
        sudo apt-get install -y --no-install-recommends gettext-base
    fi
    local release='2026.12.0'
    local binary_url="https://github.com/cloudflare/cloudflared/releases/download/$release/cloudflared-linux-amd64"
    local digest='55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef'
    curl --fail --silent --show-error --location --retry 2 --max-time 45 \
        "$binary_url" --output "$RUNNER_TEMP/deepracer-cloudflared.download"
    printf '%s  %s\n' "$digest" "$RUNNER_TEMP/deepracer-cloudflared.download" | sha256sum --check
    install -m 0755 "$RUNNER_TEMP/deepracer-cloudflared.download" "$RUNNER_TEMP/deepracer-cloudflared"
}

start_live_view() {
    if [[ ! -x "$RUNNER_TEMP/deepracer-cloudflared" ]]; then
        printf '::warning::cloudflared is unavailable. See the installation step.\n'
        return 1
    fi

    local viewer_log="$diagnostics_dir/viewer.log"
    local tunnel_log="$diagnostics_dir/cloudflared.log"
    # Bind the web viewer to loopback and forward MJPEG frames as they arrive.
    if ! (
        sed -i 's|"${DR_WEBVIEWER_PORT}:80"|"127.0.0.1:${DR_WEBVIEWER_PORT}:80"|' \
            "$drfc_dir/docker/docker-compose-webviewer.yml" &&
        sed -i '/^  listen 80;$/a\  proxy_buffering off;' "$drfc_dir/scripts/viewer/start.sh" &&
        timeout 35s bash "$drfc_dir/scripts/viewer/start.sh"
    ) > "$viewer_log" 2>&1; then
        printf '::warning::DeepRacer viewer setup failed. See viewer.log.\n'
        return 1
    fi

    "$RUNNER_TEMP/deepracer-cloudflared" tunnel --no-autoupdate --protocol http2 \
        --url "http://127.0.0.1:$DR_WEBVIEWER_PORT" > "$tunnel_log" 2>&1 &
    tunnel_pid=$!

    local deadline=$(( SECONDS + 45 ))
    local url
    while (( SECONDS < deadline )) && kill -0 "$tunnel_pid" 2>/dev/null; do
        url=$(grep -oEm1 'https://[a-z0-9-]+\.trycloudflare\.com' "$tunnel_log" || true)
        if [[ -n $url ]] && curl --fail --silent --max-time 3 "$url/" >/dev/null; then
            # The unadorned follow camera works with AWS Kinesis disabled.
            url="$url/?camera=main_camera"
            printf 'Live DeepRacer viewer: %s\n' "$url"
            return 0
        fi
        sleep 2
    done
    printf '::warning::Cloudflare Quick Tunnel did not become ready. See cloudflared.log.\n'
    return 1
}

checkpoint_name() {
    local model_dir="$1/model"
    local name
    [[ -s "$model_dir/.coach_checkpoint" ]] || return 1
    name=$(<"$model_dir/.coach_checkpoint")
    [[ $name =~ ^[0-9]+_Step-[0-9]+\.ckpt$ ]] || return 1
    [[ -s "$model_dir/$name.index" && -s "$model_dir/model_metadata.json" ]] || return 1
    compgen -G "$model_dir/$name.data-*" >/dev/null || return 1
    jq -e --arg name "$name" '.last_checkpoint.name == $name' \
        "$model_dir/deepracer_checkpoints.json" >/dev/null 2>&1 || return 1
    printf '%s\n' "$name"
}

prepare() {
    mkdir -p "$diagnostics_dir"
    {
        git -C "$project_dir" rev-parse HEAD
        git -C "$drfc_dir" rev-parse HEAD
        nproc
        free -h
        df -h /
    } > "$diagnostics_dir/runner.txt"
    cp -r "$project_dir/config" "$diagnostics_dir/config"
    docker info --format 'Docker {{.ServerVersion}}'
    docker compose version
    aws --version

    # Standard hosted images may have little free disk after unpacking the SimApp image.
    if [[ "$RUNNER_ENVIRONMENT" == github-hosted ]] &&
        (( $(df -Pk / | awk 'NR==2 {print $4}') < 20 * 1024 * 1024 )); then
        sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/.ghcup
        df -h /
    fi

    local minio_version='RELEASE.2025-10-15T17-29-55Z'
    build_minio "$minio_version"
    python3 -m venv "$drfc_dir/.venv"
    "$drfc_dir/.venv/bin/pip" install --quiet --disable-pip-version-check -r "$drfc_dir/requirements.txt"
    bash "$drfc_dir/bin/init.sh" -c local -a cpu -s compose
    local simapp_version
    simapp_version=$(jq -er '.containers.simapp' "$drfc_dir/defaults/dependencies.json")
    docker image inspect "awsdeepracercommunity/deepracer-simapp:${simapp_version}-cpu" >/dev/null

    # The pinned DRfC release hardcodes the Docker Hub image in its MinIO compose file.
    sed -i 's|image: minio/minio:|image: deepracer-local/minio:|' "$drfc_dir/docker/docker-compose-local.yml"
    set_drfc_value system DR_MINIO_IMAGE "$minio_version"
    set_drfc_value system DR_CAMERA_KVS_ENABLE False
    set_drfc_value run DR_WORLD_NAME "$TRACK_ID"
    set_drfc_value run DR_LOCAL_S3_MODEL_PREFIX "training-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
    cp "$project_dir/config/"{reward_function.py,model_metadata.json,hyperparameters.json} "$drfc_dir/custom_files/"

    if [[ -n ${RESUME_RUN_ID:-} ]]; then
        checkpoint_name "$resume_dir" || fail 'The selected artifact has no complete last checkpoint.'
        # The action space and network must match the source checkpoint.
        if ! diff -q <(jq -S . "$resume_dir/model/model_metadata.json") \
            <(jq -S . "$drfc_dir/custom_files/model_metadata.json") >/dev/null; then
            fail 'For continuation, config/model_metadata.json must match the source model metadata.'
        fi
        set_drfc_value run DR_LOCAL_S3_PRETRAINED True
    fi
    cp "$drfc_dir/run.env" "$diagnostics_dir/run.env"
    printf 'minutes=%s\nresume_run_id=%s\nresume_attempt=%s\n' \
        "$TRAIN_MINUTES" "${RESUME_RUN_ID:-}" "$RESUME_ATTEMPT" > "$diagnostics_dir/request.txt"

    activate_drfc
    local minio_container
    minio_container=$(docker ps -q --filter 'label=com.docker.compose.project=s3' \
        --filter 'label=com.docker.compose.service=minio')
    [[ -n $minio_container ]] || fail 'MinIO did not start. Check the Docker Compose error above.'
    # Docker publishes the port before MinIO is ready, which can reset early connections.
    printf 'Waiting up to 60 seconds for MinIO to become ready.\n'
    curl --fail --silent --show-error --retry 30 --retry-all-errors --retry-delay 2 \
        --retry-max-time 60 --max-time 5 "$DR_LOCAL_S3_ENDPOINT_URL/minio/health/ready" >/dev/null ||
        fail 'MinIO did not become ready. See s3-minio-1.log in the diagnostics artifact.'
    if ! minio s3api head-bucket --bucket "$DR_LOCAL_S3_BUCKET" 2>/dev/null; then
        minio s3api create-bucket --bucket "$DR_LOCAL_S3_BUCKET" >/dev/null
    fi
    if [[ -n ${RESUME_RUN_ID:-} ]]; then
        minio s3 sync "$resume_dir/model/" "s3://$DR_LOCAL_S3_BUCKET/$DR_LOCAL_S3_PRETRAINED_PREFIX/model/" \
            --exclude '.lock' --exclude '.finished' --exclude '.ready' --no-progress
    fi
    dr-upload-custom-files
}

train() {
    activate_drfc
    dr-start-training -q

    local project_label="label=com.docker.compose.project=deepracer-$DR_RUN_ID"
    local coach simulator trainer status exit_code
    coach=$(docker ps -aq --filter "$project_label" --filter 'label=com.docker.compose.service=rl_coach')
    simulator=$(docker ps -aq --filter "$project_label" --filter 'label=com.docker.compose.service=robomaker')
    [[ -n $coach && -n $simulator ]] || fail 'DeepRacer did not create the training services.'

    local startup_deadline=$(( SECONDS + 480 ))
    local training_deadline=0
    printf 'Waiting for SageMaker Local. The training timer starts when its container is running.\n'
    # RL Coach forwards SageMaker Local output to its own console.
    docker logs --follow "$coach" &
    log_pid=$!
    tunnel_pid=''
    trap 'kill "$log_pid" ${tunnel_pid:+"$tunnel_pid"} 2>/dev/null || true' EXIT

    while true; do
        read -r status exit_code <<< "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$coach")"
        if [[ $status == exited || $status == dead ]]; then
            if [[ $exit_code == 0 && $training_deadline != 0 ]]; then
                printf 'Training completed before its time limit.\n'
                return 0
            fi
            fail "RL Coach stopped (status: $status, exit code: $exit_code)."
        fi
        read -r status exit_code <<< "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$simulator")"
        if [[ ( $status == exited || $status == dead ) && $exit_code != 0 ]]; then
            fail "Robomaker stopped (status: $status, exit code: $exit_code)."
        fi

        if (( training_deadline == 0 )); then
            trainer=$(dr-find-sagemaker)
            if [[ -n $trainer ]]; then
                training_deadline=$(( SECONDS + 60 * TRAIN_MINUTES ))
                printf 'SageMaker Local has started. Training budget: %s minutes.\n' "$TRAIN_MINUTES"
                if [[ ${LIVE_VIEW:-false} == true ]]; then
                    start_live_view || true
                fi
            elif (( SECONDS >= startup_deadline )); then
                fail 'SageMaker Local did not start within eight minutes.'
            fi
        elif (( SECONDS >= training_deadline )); then
            printf 'Training time limit reached.\n'
            return 0
        fi
        sleep 5
    done
}

collect() {
    mkdir -p "$diagnostics_dir"
    docker ps -a > "$diagnostics_dir/containers.txt" || true

    local id name
    while read -r id name; do
        docker logs --timestamps "$id" > "$diagnostics_dir/$name.log" 2>&1 || true
    done < <(docker ps -a --format '{{.ID}} {{.Names}}')

    [[ -f "$drfc_dir/run.env" && -f "$drfc_dir/system.env" ]] || return 0
    docker ps -q --filter 'label=com.docker.compose.project=s3' | grep -q . || return 0
    activate_drfc
    timeout 90s bash "$drfc_dir/scripts/training/stop.sh" >> "$diagnostics_dir/cleanup.log" 2>&1 ||
        printf '::warning::Upstream shutdown did not finish. See cleanup.log.\n'

    local model_uri="s3://$DR_LOCAL_S3_BUCKET/$DR_LOCAL_S3_MODEL_PREFIX/"
    if ! minio s3 sync "$model_uri" "$model_dir/" --no-progress > "$diagnostics_dir/export.log" 2>&1; then
        cat "$diagnostics_dir/export.log" >&2
        fail 'Model export from MinIO failed.'
    fi
    # Keep metrics available even if the run ended before a checkpoint was recorded.
    if [[ -d "$model_dir/metrics" ]]; then
        cp -r "$model_dir/metrics" "$diagnostics_dir/metrics"
    fi

    local name_of_checkpoint
    if name_of_checkpoint=$(checkpoint_name "$model_dir"); then
        printf '%s\n' "$name_of_checkpoint" > "$diagnostics_dir/checkpoint.txt"
        printf 'checkpoint=true\n' >> "$GITHUB_OUTPUT"
    else
        printf '::warning::No complete training checkpoint was exported.\n'
    fi
}

summary() {
    {
        printf '## DeepRacer 训练\n\n'
        printf -- '- 赛道 `%s`，训练时间上限 %s 分钟\n' "$TRACK_ID" "$TRAIN_MINUTES"
        if [[ -n ${RESUME_RUN_ID:-} ]]; then
            printf -- '- 续训来源 Run ID `%s`，第 %s 次尝试\n' "$RESUME_RUN_ID" "$RESUME_ATTEMPT"
        fi
        if [[ -n ${MODEL_URL:-} ]]; then
            printf -- '- [下载模型和检查点](%s)\n' "$MODEL_URL"
            printf -- '- 续训时填写 Run ID `%s`，尝试序号 `%s`\n' "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
        else
            printf -- '- 本次运行没有上传可续训模型。请查看运行日志和诊断文件。\n'
        fi
    } >> "$GITHUB_STEP_SUMMARY"
}

case "${1:-}" in
    validate) validate ;;
    install-tunnel) install_tunnel ;;
    prepare|train|collect|summary)
        : "${RUNNER_TEMP:?RUNNER_TEMP is required}"
        diagnostics_dir="$RUNNER_TEMP/deepracer-diagnostics"
        model_dir="$RUNNER_TEMP/deepracer-model"
        resume_dir="$RUNNER_TEMP/deepracer-resume"
        "$1"
        ;;
    *) fail 'Usage: train.sh {validate|prepare|train|collect|summary|install-tunnel}' ;;
esac
