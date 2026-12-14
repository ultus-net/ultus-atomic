# shellcheck shell=bash
# Reader for the /usr/share/ultus/services.d fragments. Ingress, health, backup
# and the update window source this file, so the fragment format has one parser.

fragment_error=

# fragment_parse FILE sets FRAGMENT_NAME, FRAGMENT_LISTEN_PORT,
# FRAGMENT_TARGET_PORT, FRAGMENT_HEALTH_PATH and FRAGMENT_QUIESCE. It returns 1
# and sets fragment_error on a key the readers do not publish.
fragment_parse() {
  local file=$1 line key value
  FRAGMENT_NAME= FRAGMENT_LISTEN_PORT= FRAGMENT_TARGET_PORT=
  FRAGMENT_HEALTH_PATH= FRAGMENT_QUIESCE=false
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    key=${line%%=*} value=${line#*=}
    case $key in
      name) FRAGMENT_NAME=$value ;;
      listen_port) FRAGMENT_LISTEN_PORT=$value ;;
      target_port) FRAGMENT_TARGET_PORT=$value ;;
      health_path) FRAGMENT_HEALTH_PATH=$value ;;
      quiesce) FRAGMENT_QUIESCE=$value ;;
      *)
        fragment_error="$file has a key the readers ignore: $key"
        return 1
        ;;
    esac
  done <"$file"
}

# fragment_files DIR prints every fragment path and nothing when the directory
# is absent.
fragment_files() {
  local file
  for file in "$1"/*.conf; do
    [[ -f $file ]] && printf '%s\n' "$file"
  done
}
