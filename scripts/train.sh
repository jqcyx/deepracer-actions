#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
drfc_dir="$project_dir/.drfc"

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

validate() {
    case "$RUN_MODE" in
        train)
            [[ ${TRAIN_MINUTES:-} =~ ^[1-9][0-9]{1,2}$ ]] && (( TRAIN_MINUTES <= 300 )) ||
                fail 'minutes must be an integer from 10 to 300.' ;;
        evaluate)
            [[ -n ${RESUME_RUN_ID:-} ]] || fail 'Evaluation requires the source training Run ID.' ;;
        *) fail 'mode must be train or evaluate.' ;;
    esac
    if [[ $RUN_MODE == evaluate || ${AUTO_EVALUATE:-false} == true ]]; then
        [[ ${EVAL_TRIALS:-} =~ ^[1-9][0-9]?$ ]] && (( EVAL_TRIALS <= 20 )) ||
            fail 'evaluation_trials must be an integer from 1 to 20.'
    fi
    [[ ${TRACK_ID:-} =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,79}$ ]] ||
        fail 'track must be a SimApp world ID using letters, digits, underscores or hyphens.'
    [[ -z ${RESUME_RUN_ID:-} || ${RESUME_RUN_ID} =~ ^[1-9][0-9]{0,19}$ ]] ||
        fail 'resume_run_id must be the numeric GitHub Actions run ID.'
    [[ ${RESUME_ATTEMPT:-} =~ ^[1-9][0-9]{0,8}$ ]] ||
        fail 'resume_attempt must be a positive integer.'

    [[ $RUN_MODE == train ]] || return 0
    load_training_config
    local file
    for file in "$action_file" "$hyperparameter_file"; do
        jq -es 'length == 1 and (.[0] | type == "object")' "$file" >/dev/null ||
            fail "Expected one JSON object in ${file#"$project_dir/"}."
    done
    python3 -m py_compile "$reward_file"
}

config_file() {
    local input="$1" name="$2" directory="$3" extension="$4" default_file="$5"
    [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] ||
        fail "$input must be a file name without an extension, using letters, digits, hyphens or underscores."
    local relative_path="config/$directory/$name.$extension"
    if [[ $name == default ]]; then
        relative_path="config/$default_file"
    fi
    [[ -f "$project_dir/$relative_path" ]] || fail "$input could not find $relative_path."
    printf '%s\n' "$project_dir/$relative_path"
}

load_training_config() {
    reward_file=$(config_file reward_function "$REWARD_CONFIG" rewards py reward_function.py)
    action_file=$(config_file action_space "$ACTION_CONFIG" action-spaces json model_metadata.json)
    hyperparameter_file=$(config_file hyperparameters "$HYPERPARAMETER_CONFIG" hyperparameters json hyperparameters.json)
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
    local viewer_project="deepracer-$DR_RUN_ID"
    if [[ $RUN_MODE == evaluate ]]; then
        viewer_project="deepracer-eval-$DR_RUN_ID"
    elif ! (
        mkdir -p "$live_graph_dir" &&
        python3 "$project_dir/scripts/training_graph.py" "$live_metrics_dir" "$live_graph_dir" --live &&
        printf '      - ${DR_DIR}/tmp/live-training-graph:/usr/share/nginx/html/training-graph:ro\n' \
            >> "$drfc_dir/docker/docker-compose-webviewer.yml" &&
        sed -i '/^  listen 80;$/a\  location /training-graph/ { root /usr/share/nginx/html; add_header Cache-Control no-store; }' \
            "$drfc_dir/scripts/viewer/start.sh"
    ) > "$viewer_log" 2>&1; then
        printf '::warning::Training chart setup failed. See viewer.log.\n'
        tail -n 15 "$viewer_log"
        return 1
    fi
    # Point the upstream viewer at the active Compose project and stream frames without buffering.
    if ! (
        sed -i 's|"${DR_WEBVIEWER_PORT}:80"|"127.0.0.1:${DR_WEBVIEWER_PORT}:80"|' \
            "$drfc_dir/docker/docker-compose-webviewer.yml" &&
        sed -i '/^  listen 80;$/a\  proxy_buffering off;' "$drfc_dir/scripts/viewer/start.sh" &&
        sed -i "s|--filter name=\"deepracer-\${DR_RUN_ID}\"|--filter label=com.docker.compose.project=$viewer_project|" \
            "$drfc_dir/scripts/viewer/start.sh" &&
        python3 "$project_dir/scripts/viewer.py" "$drfc_dir/scripts/viewer/index.template.html" "$RUN_MODE" &&
        timeout 35s bash "$drfc_dir/scripts/viewer/start.sh"
    ) >> "$viewer_log" 2>&1; then
        printf '::warning::DeepRacer viewer setup failed. See viewer.log.\n'
        tail -n 15 "$viewer_log"
        return 1
    fi

    local origin="http://127.0.0.1:$DR_WEBVIEWER_PORT"
    if ! curl --fail --silent --show-error --retry 3 --retry-connrefused --retry-delay 1 \
        --max-time 3 "$origin/" >/dev/null; then
        printf '::warning::The local viewer did not respond on port %s.\n' "$DR_WEBVIEWER_PORT"
        tail -n 15 "$viewer_log"
        return 1
    fi

    printf 'Starting Cloudflare Quick Tunnel for the DeepRacer viewer.\n'
    local deadline=$(( SECONDS + 90 ))
    local attempt url='' retry_delay
    : > "$tunnel_log"
    for attempt in 1 2 3; do
        printf 'Quick Tunnel provisioning attempt %s of 3.\n' "$attempt" >> "$tunnel_log"
        "$RUNNER_TEMP/deepracer-cloudflared" tunnel --no-autoupdate --protocol http2 \
            --url "$origin" >> "$tunnel_log" 2>&1 &
        tunnel_pid=$!
        while (( SECONDS < deadline )) && kill -0 "$tunnel_pid" 2>/dev/null; do
            url=$(grep -oEm1 'https://[a-z0-9-]+\.trycloudflare\.com' "$tunnel_log" || true)
            [[ -z $url ]] || break
            sleep 2
        done
        # Retry provisioning only if cloudflared exited and this attempt received HTTP 429.
        if [[ -n $url ]] || kill -0 "$tunnel_pid" 2>/dev/null; then
            break
        fi
        wait "$tunnel_pid" || true
        tunnel_pid=''
        retry_delay=$(( attempt * 10 ))
        if (( attempt == 3 || SECONDS + retry_delay >= deadline )) ||
            ! tail -n 1 "$tunnel_log" | grep -Fq 'quick tunnel provisioning failed with status 429:'; then
            break
        fi
        printf 'Cloudflare Quick Tunnel provisioning returned HTTP 429. Retrying in %s seconds.\n' "$retry_delay"
        sleep "$retry_delay"
    done

    if [[ -n $url ]]; then
        url="$url/?camera=main_camera"
        printf '::notice title=Live DeepRacer viewer::%s\n' "$url"
    fi
    while (( SECONDS < deadline )) && kill -0 "$tunnel_pid" 2>/dev/null; do
        if [[ -n $url ]] && curl --fail --silent --max-time 3 "$url" >/dev/null; then
            printf 'Live DeepRacer viewer: %s\n' "$url"
            return 0
        fi
        sleep 2
    done
    if [[ -n $url ]] && kill -0 "$tunnel_pid" 2>/dev/null; then
        printf '::warning::Viewer URL was assigned but the runner could not verify it yet. Try %s\n' "$url"
        tail -n 15 "$tunnel_log"
        return 0
    fi
    printf '::warning::Cloudflare Quick Tunnel did not become ready. See cloudflared.log.\n'
    tail -n 15 "$tunnel_log"
    return 1
}

publish_live_training_graph() {
    local metrics_uri="s3://$DR_LOCAL_S3_BUCKET/$DR_LOCAL_S3_METRICS_PREFIX/TrainingMetrics.json"
    local checkpoint_uri="s3://$DR_LOCAL_S3_BUCKET/$DR_LOCAL_S3_MODEL_PREFIX/model/deepracer_checkpoints.json"
    local -a s3=(timeout 6s aws --profile "$DR_LOCAL_S3_PROFILE" --endpoint-url "$DR_LOCAL_S3_ENDPOINT_URL" s3 cp --no-progress)
    mkdir -p "$live_metrics_dir/metrics" "$live_metrics_dir/model"
    while true; do
        if "${s3[@]}" "$metrics_uri" "$live_metrics_dir/metrics/TrainingMetrics.json" >/dev/null 2>&1; then
            "${s3[@]}" "$checkpoint_uri" "$live_metrics_dir/model/deepracer_checkpoints.json" >/dev/null 2>&1 || true
            python3 "$project_dir/scripts/training_graph.py" "$live_metrics_dir" "$live_graph_dir" --live
        fi
        sleep 10
    done
}

checkpoint_name() {
    local model_dir="$1/model"
    local name first_shard shard_count shard index
    if [[ ! -s "$model_dir/.coach_checkpoint" ]]; then
        printf 'Missing model/.coach_checkpoint.\n' >&2
        return 1
    fi
    name=$(<"$model_dir/.coach_checkpoint")
    if [[ ! $name =~ ^[0-9]+_Step-[0-9]+\.ckpt$ ]]; then
        printf 'Unrecognized name in model/.coach_checkpoint.\n' >&2
        return 1
    fi
    if [[ ! -s "$model_dir/$name.index" || ! -s "$model_dir/model_metadata.json" ]]; then
        printf 'Missing index or model metadata for %s.\n' "$name" >&2
        return 1
    fi
    local -a first_shards=("$model_dir/$name".data-00000-of-*)
    first_shard=${first_shards[0]##*/}
    if [[ ${#first_shards[@]} != 1 || ! $first_shard =~ \.data-00000-of-([0-9]{5})$ ]]; then
        printf 'Missing or ambiguous TensorFlow data shards for %s.\n' "$name" >&2
        return 1
    fi
    shard_count=${BASH_REMATCH[1]}
    (( 10#$shard_count > 0 )) || return 1
    for (( index=0; index < 10#$shard_count; index++ )); do
        printf -v shard '%s.data-%05d-of-%s' "$name" "$index" "$shard_count"
        if [[ ! -s "$model_dir/$shard" ]]; then
            printf 'Missing or empty TensorFlow shard %s.\n' "$shard" >&2
            return 1
        fi
    done
    printf '%s\n' "$name"
}

normalize_checkpoint_index() {
    local index="$1/model/deepracer_checkpoints.json"
    local name="$2"
    if [[ ! -e $index ]]; then
        printf '{}\n' > "$index"
    fi
    if jq -es --arg name "$name" 'length == 1 and .[0].last_checkpoint.name == $name' "$index" >/dev/null; then
        return 0
    fi
    # RL Coach writes weights before Robomaker updates the evaluation index. Keep the best entry,
    # and leave the newest checkpoint's evaluation score unset when no matching score was written.
    jq -es --arg name "$name" '
        if length == 1 and (.[0] | type == "object") then
            .[0] | .last_checkpoint = {name: $name, avg_eval_metric: null, time_stamp: null}
        else error("Expected one checkpoint index object") end
    ' "$index" > "$index.tmp" && mv -f "$index.tmp" "$index"
}

prepare() {
    mkdir -p "$diagnostics_dir"
    if [[ $RUN_MODE == train ]]; then
        load_training_config
        mkdir -p "$diagnostics_dir/config"
        cp "$reward_file" "$diagnostics_dir/config/reward_function.py"
        cp "$action_file" "$diagnostics_dir/config/model_metadata.json"
        cp "$hyperparameter_file" "$diagnostics_dir/config/hyperparameters.json"
        printf '%s\n' "${reward_file#"$project_dir/"}" "${action_file#"$project_dir/"}" \
            "${hyperparameter_file#"$project_dir/"}" > "$diagnostics_dir/config/sources.txt"
    fi
    if [[ -n ${RESUME_RUN_ID:-} ]]; then
        local name_of_checkpoint
        name_of_checkpoint=$(checkpoint_name "$resume_dir") || fail 'The selected artifact has no complete last checkpoint.'
        normalize_checkpoint_index "$resume_dir" "$name_of_checkpoint" || fail 'Could not update the selected model checkpoint index.'
        if [[ $RUN_MODE == train ]] &&
            ! jq -es --slurpfile source "$resume_dir/model/model_metadata.json" \
                'length == 1 and $source == .' "$action_file" >/dev/null; then
            fail "For continuation, action_space=$ACTION_CONFIG must match the source model metadata."
        fi
    fi
    {
        git -C "$project_dir" rev-parse HEAD
        git -C "$drfc_dir" rev-parse HEAD
        nproc
        free -h
        df -h /
    } > "$diagnostics_dir/runner.txt"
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
    if [[ ${LIVE_VIEW:-false} == true ]]; then
        set_drfc_value system DR_CAMERA_SUB_ENABLE True
    fi
    set_drfc_value run DR_WORLD_NAME "$TRACK_ID"
    local run_key="${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
    if [[ $RUN_MODE == evaluate ]]; then
        set_drfc_value run DR_LOCAL_S3_MODEL_PREFIX "evaluation-$run_key"
        set_drfc_value run DR_EVAL_NUMBER_OF_TRIALS "$EVAL_TRIALS"
        set_drfc_value run DR_EVAL_IS_CONTINUOUS False
        set_drfc_value run DR_EVAL_MAX_RESETS 0
        if [[ ${EVAL_VIDEO:-false} == true ]]; then
            set_drfc_value system DR_CAMERA_SUB_ENABLE True
            set_drfc_value run DR_EVAL_SAVE_MP4 True
        fi
    else
        set_drfc_value run DR_LOCAL_S3_MODEL_PREFIX "training-$run_key"
        cp "$diagnostics_dir/config/"{reward_function.py,model_metadata.json,hyperparameters.json} "$drfc_dir/custom_files/"
        if [[ -n ${RESUME_RUN_ID:-} ]]; then
            set_drfc_value run DR_LOCAL_S3_PRETRAINED True
        fi
    fi
    cp "$drfc_dir/run.env" "$diagnostics_dir/run.env"
    printf 'mode=%s\nminutes=%s\nevaluation_trials=%s\nresume_run_id=%s\nresume_attempt=%s\n' \
        "$RUN_MODE" "${TRAIN_MINUTES:-}" "${EVAL_TRIALS:-}" "${RESUME_RUN_ID:-}" "$RESUME_ATTEMPT" \
        > "$diagnostics_dir/request.txt"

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
        local source_prefix="$DR_LOCAL_S3_PRETRAINED_PREFIX"
        if [[ $RUN_MODE == evaluate ]]; then
            source_prefix="$DR_LOCAL_S3_MODEL_PREFIX"
        fi
        minio s3 sync "$resume_dir/model/" "s3://$DR_LOCAL_S3_BUCKET/$source_prefix/model/" \
            --exclude '.lock' --exclude '.finished' --exclude '.ready' --no-progress
    fi
    if [[ $RUN_MODE == train ]]; then
        dr-upload-custom-files
    fi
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
    metrics_pid=''
    trap 'kill "$log_pid" ${tunnel_pid:+"$tunnel_pid"} ${metrics_pid:+"$metrics_pid"} 2>/dev/null || true' EXIT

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
                if [[ ${LIVE_VIEW:-false} == true ]] && start_live_view; then
                    publish_live_training_graph > "$diagnostics_dir/live-graph.log" 2>&1 &
                    metrics_pid=$!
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

evaluate() {
    activate_drfc
    dr-start-evaluation -q
    local simulator exit_code
    simulator=$(docker ps -aq --filter "label=com.docker.compose.project=deepracer-eval-$DR_RUN_ID" \
        --filter 'label=com.docker.compose.service=robomaker')
    [[ -n $simulator ]] || fail 'DeepRacer did not create the evaluation simulator.'

    docker logs --follow "$simulator" &
    log_pid=$!
    tunnel_pid=''
    trap 'kill "$log_pid" ${tunnel_pid:+"$tunnel_pid"} 2>/dev/null || true' EXIT
    if [[ ${LIVE_VIEW:-false} == true ]]; then
        start_live_view || true
    fi
    exit_code=$(docker wait "$simulator")
    [[ $exit_code == 0 ]] || fail "Evaluation simulator exited with status $exit_code."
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
    if [[ $RUN_MODE == evaluate ]]; then
        timeout 90s bash "$drfc_dir/scripts/evaluation/stop.sh" >> "$diagnostics_dir/cleanup.log" 2>&1 ||
            printf '::warning::Evaluation shutdown did not finish. See cleanup.log.\n'
        local result_uri="s3://$DR_LOCAL_S3_BUCKET/$DR_LOCAL_S3_MODEL_PREFIX/"
        mkdir -p "$evaluation_dir"
        local worker_log="$diagnostics_dir/deepracer-eval-$DR_RUN_ID-robomaker-1.log"
        if [[ -s $worker_log ]]; then
            cp "$worker_log" "$evaluation_dir/robomaker.log"
        fi
        minio s3 sync "$result_uri" "$evaluation_dir/" --exclude '*' \
            --include 'metrics/evaluation/*.json' --include 'evaluation-*/*' --include 'mp4/*.mp4' --no-progress ||
            printf '::warning::Some evaluation objects could not be downloaded from MinIO.\n'
        python3 "$project_dir/scripts/evaluation_analysis.py" "$evaluation_dir"
        if [[ -n $(find "$evaluation_dir" -type f -size +0c -print -quit) ]]; then
            printf 'evaluation=true\n' >> "$GITHUB_OUTPUT"
        fi
        return
    fi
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
        python3 "$project_dir/scripts/training_graph.py" "$model_dir" "$diagnostics_dir" ||
            printf '::warning::Could not generate the training graph. Raw training metrics were preserved.\n'
    fi

    local name_of_checkpoint
    if name_of_checkpoint=$(checkpoint_name "$model_dir" 2> "$diagnostics_dir/checkpoint-validation.log") &&
        normalize_checkpoint_index "$model_dir" "$name_of_checkpoint" 2>> "$diagnostics_dir/checkpoint-validation.log"; then
        printf '%s\n' "$name_of_checkpoint" > "$diagnostics_dir/checkpoint.txt"
        printf 'checkpoint=true\n' >> "$GITHUB_OUTPUT"
    else
        cat "$diagnostics_dir/checkpoint-validation.log" >&2
        printf '::warning::No complete training checkpoint was exported.\n'
    fi
}

summary() {
    if [[ $RUN_MODE == evaluate ]]; then
        local report_status=0
        python3 "$project_dir/scripts/evaluation_report.py" "$evaluation_dir" \
            "$TRACK_ID" "$RESUME_RUN_ID" "$RESUME_ATTEMPT" "$EVAL_TRIALS" >> "$GITHUB_STEP_SUMMARY" || report_status=$?
        if [[ -n ${EVALUATION_URL:-} ]]; then
            printf '\n[下载评估包](%s)\n' "$EVALUATION_URL" >> "$GITHUB_STEP_SUMMARY"
        fi
        if [[ ${EVAL_VIDEO:-false} == true ]] &&
            { [[ ! -d "$evaluation_dir/mp4" ]] || [[ -z $(find "$evaluation_dir/mp4" -name '*.mp4' -size +0c -print -quit) ]]; }; then
            printf '\n本次评估没有导出 MP4。可在评估日志中检查录像保存过程。\n' >> "$GITHUB_STEP_SUMMARY"
        fi
        return "$report_status"
    fi
    {
        printf '## DeepRacer 训练\n\n'
        printf -- '- 赛道 `%s`，训练时间上限 %s 分钟\n' "$TRACK_ID" "$TRAIN_MINUTES"
        printf -- '- 奖励函数 `%s`，动作空间 `%s`，超参数 `%s`\n' \
            "$REWARD_CONFIG" "$ACTION_CONFIG" "$HYPERPARAMETER_CONFIG"
        if [[ -n ${LOGS_URL:-} && -f "$diagnostics_dir/training-graph.html" ]]; then
            printf -- '- [下载训练趋势图和 CSV](%s)\n' "$LOGS_URL"
        fi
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

RUN_MODE=${RUN_MODE:-train}
REWARD_CONFIG=${REWARD_CONFIG:-default}
ACTION_CONFIG=${ACTION_CONFIG:-default}
HYPERPARAMETER_CONFIG=${HYPERPARAMETER_CONFIG:-default}
case "${1:-}" in
    validate) validate ;;
    install-tunnel) install_tunnel ;;
    prepare|train|evaluate|collect|summary)
        : "${RUNNER_TEMP:?RUNNER_TEMP is required}"
        diagnostics_dir="$RUNNER_TEMP/deepracer-diagnostics"
        model_dir="$RUNNER_TEMP/deepracer-model"
        evaluation_dir="$RUNNER_TEMP/deepracer-evaluation"
        live_graph_dir="$drfc_dir/tmp/live-training-graph"
        live_metrics_dir="$RUNNER_TEMP/deepracer-live-metrics"
        resume_dir="$RUNNER_TEMP/deepracer-resume"
        "$1"
        ;;
    *) fail 'Usage: train.sh {validate|prepare|train|evaluate|collect|summary|install-tunnel}' ;;
esac
