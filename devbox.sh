#!/usr/bin/env bash
set -euo pipefail

NAME="devbox"
IMAGE="ubuntu:26.04"
USER_NAME="$(id -un)"
USER_UID="$(id -u)"
USER_GID="$(id -g)"
HOME_DIR="${HOME}"
BIN_DIR="${HOME}/.local/bin"
INSTALL_PATH="${BIN_DIR}/devbox"
FISH_CONF="${HOME}/.config/fish/conf.d/devbox.fish"
APP_CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/devbox"

usage() {
	printf 'usage: %s <create|enter|rm|install|uninstall> [command...]\n' "${0##*/}"
	printf '  create     create the %s container (integrated Ubuntu 26.04, without your home directory)\n' "${NAME}"
	printf '  enter      enter the container (GUI, audio and USB integrated)\n'
	printf '  rm         remove the container (everything inside it is lost)\n'
	printf '  install    copy this script to %s and make it available as "devbox"\n' "${INSTALL_PATH}"
	printf '  uninstall  remove the installed "devbox"\n'
	printf '\ncreate options:\n'
	printf '  --shared-dirs DIR [DIR...]  share host directories at the same path inside the container\n'
}

container_exists() {
	podman container exists "${NAME}" 2>/dev/null
}

prepare_xauthority() {
	xauthority_file="${APP_CACHE_DIR}/xauthority"
	mkdir -p "${APP_CACHE_DIR}"
	if [ ! -e "${xauthority_file}" ]; then
		: > "${xauthority_file}"
		chmod 0600 "${xauthority_file}"
	fi

	host_xauthority="${XAUTHORITY:-${HOME_DIR}/.Xauthority}"
	if [ -n "${DISPLAY:-}" ] && command -v xauth >/dev/null 2>&1; then
		cookie="$(xauth -f "${host_xauthority}" nlist "${DISPLAY}" 2>/dev/null || :)"
		if [ -n "${cookie}" ]; then
			xauth -f "${host_xauthority}" extract - "${DISPLAY}" > "${xauthority_file}" 2>/dev/null || :
		fi
	elif [ -f "${host_xauthority}" ]; then
		cp -f "${host_xauthority}" "${xauthority_file}" 2>/dev/null || :
	fi
}

_db_first_setup() {
	container_user_name="$1"
	container_user_uid="$2"
	container_user_gid="$3"
	container_user_home="$4"

	export DEBIAN_FRONTEND=noninteractive

	HOST_LOCALE="${LANG:-}"
	if [ -z "${HOST_LOCALE}" ] || [ "${HOST_LOCALE}" = "C.UTF-8" ]; then
		HOST_LOCALE="en_US.UTF-8"
	fi

	rm -f /etc/dpkg/dpkg.cfg.d/excludes
	apt-get update

	shell_pkg="$(basename "${SHELL:-bash}")"
	if ! apt-get install -y "${shell_pkg}"; then
		shell_pkg="bash"
	fi

	deps="
		${shell_pkg}
		apt-utils
		bash-completion
		bc
		bzip2
		curl
		dialog
		diffutils
		findutils
		gnupg
		gnupg2
		gpgsm
		hostname
		iproute2
		iputils-ping
		keyutils
		language-pack-en
		less
		libcap2-bin
		libkrb5-3
		libnss-mdns
		libnss-myhostname
		libvte-2.9*-common
		libvte-common
		locales
		lsof
		man-db
		manpages
		mtr
		ncurses-base
		openssh-client
		passwd
		pigz
		pinentry-curses
		procps
		rsync
		sudo
		tcpdump
		time
		traceroute
		tree
		tzdata
		unzip
		util-linux
		wget
		xauth
		xz-utils
		zip
		libgl1
		libegl-mesa0
		libegl1-mesa
		libgl1-mesa-glx
		libegl1
		libglx-mesa0
		libvulkan1
		mesa-vulkan-drivers
	"
	apt-get install -y $(apt-cache show ${deps} 2>/dev/null | grep '^Package:' | sort -u | cut -d' ' -f2-)

	if [ -e /etc/locale.gen ] && {
		! locale -a | grep -qi en_us.utf8 || ! locale -a | grep -qi "$(printf '%s' "${HOST_LOCALE}" | tr -d '-')"
	}; then
		sed -i 's|#.*en_US.UTF-8|en_US.UTF-8|g' /etc/locale.gen
		sed -i "s|#.*${HOST_LOCALE}|${HOST_LOCALE}|g" /etc/locale.gen
		locale-gen
		update-locale LC_ALL="${HOST_LOCALE}" LANG="${HOST_LOCALE}"
		dpkg-reconfigure locales
	fi

	if [ ! -e /usr/share/zoneinfo/UTC ]; then
		apt-get --reinstall install -y tzdata
	fi

	existing_group="$(getent group "${container_user_gid}" | cut -d: -f1 || true)"
	existing_user="$(getent passwd "${container_user_uid}" | cut -d: -f1 || true)"

	if [ -z "${existing_user}" ]; then
		if ! groupadd --force --gid "${container_user_gid}" "${container_user_name}"; then
			printf "%s:x:%s:\n" "${container_user_name}" "${container_user_gid}" >> /etc/group
		fi
		useradd --uid "${container_user_uid}" --gid "${container_user_gid}" --create-home --home-dir "${container_user_home}" --shell /bin/bash "${container_user_name}"
	else
		if [ "${existing_user}" != "${container_user_name}" ]; then
			usermod --login "${container_user_name}" "${existing_user}"
		fi
		usermod --home "${container_user_home}" --move-home "${container_user_name}" 2>/dev/null || usermod --home "${container_user_home}" --shell /bin/bash "${container_user_name}"
		if [ -n "${existing_group}" ] && [ "${existing_group}" != "${container_user_name}" ]; then
			groupmod --new-name "${container_user_name}" "${existing_group}"
		fi
	fi

	mkdir -p "${container_user_home}"
	if [ ! -e "${container_user_home}/.bashrc" ]; then
		cp -r /etc/skel/. "${container_user_home}/" 2>/dev/null || true
	fi
	chown -R "${container_user_uid}:${container_user_gid}" "${container_user_home}"

	usermod --append --groups sudo "${container_user_name}"
	mkdir -p /etc/sudoers.d
	printf '"%s" ALL = (root) NOPASSWD:ALL\n' "${container_user_name}" > "/etc/sudoers.d/${container_user_name}"
	chmod 0440 "/etc/sudoers.d/${container_user_name}"
}

container_init() {
	container_user_name=""
	container_user_uid=""
	container_user_gid=""
	container_user_home=""

	while [ "$#" -gt 0 ]; do
		case "$1" in
			--name)
				container_user_name="$2"
				shift 2
				;;
			--user)
				container_user_uid="$2"
				shift 2
				;;
			--group)
				container_user_gid="$2"
				shift 2
				;;
			--home)
				container_user_home="$2"
				shift 2
				;;
			*)
				shift
				;;
		esac
	done

	trap '[ "$?" -ne 0 ] && printf "Error: An error occurred\n"' EXIT
	exec 2>&1

	if [ ! -e /.containersetupdone ]; then
		set -e
		printf "devbox: Installing basic packages...\n"
		_db_first_setup "${container_user_name}" "${container_user_uid}" "${container_user_gid}" "${container_user_home}"
		touch /.containersetupdone
	fi
	set +e

	printf "devbox: Setting up devpts mounts...\n"
	grep -q "^tty:" /etc/group || printf "tty:x:5:\n" >> /etc/group
	mount -t devpts devpts -o noexec,nosuid,newinstance,ptmxmode=0666,mode=0620,gid=tty /dev/pts/
	mount --bind /dev/pts/ptmx /dev/ptmx

	mkdir -p "/run/user/${container_user_uid}"
	chown "${container_user_uid}:${container_user_gid}" "/run/user/${container_user_uid}"
	chmod 0700 "/run/user/${container_user_uid}"

	host_runtime="/run/devbox-host-runtime"
	if [ -d "${host_runtime}" ]; then
		for host_socket in "${host_runtime}"/wayland-* "${host_runtime}"/pipewire-* "${host_runtime}"/pulse; do
			[ -e "${host_socket}" ] || continue
			target_socket="/run/user/${container_user_uid}/$(basename "${host_socket}")"
			if [ -d "${host_socket}" ]; then
				mkdir -p "${target_socket}"
			else
				touch "${target_socket}"
			fi
			mount --bind "${host_socket}" "${target_socket}" 2>/dev/null || :
		done
		umount "${host_runtime}" 2>/dev/null || umount -l "${host_runtime}" 2>/dev/null || :
	fi

	printf "container_setup_done\n"
	set +x
}

create() {
	shared_dirs=()
	if [ "${1:-}" = "--shared-dirs" ]; then
		shift
		shared_dirs=("$@")
		if [ "${#shared_dirs[@]}" -eq 0 ]; then
			printf -- '--shared-dirs requires at least one directory\n' >&2
			exit 1
		fi
	elif [ "$#" -gt 0 ]; then
		printf 'unknown option: %s\n' "$1" >&2
		exit 1
	fi

	for dir in "${shared_dirs[@]}"; do
		case "${dir}" in
			*[[:space:]]*)
				printf 'shared dirs containing whitespace are not supported: %s\n' "${dir}" >&2
				exit 1
				;;
			*:*)
				printf 'shared dirs containing ":" are not supported: %s\n' "${dir}" >&2
				exit 1
				;;
		esac
	done

	if container_exists; then
		printf "container '%s' already exists (use enter; or rm before recreating)\n" "${NAME}"
		return 0
	fi

	runtime_args=()
	if command -v crun >/dev/null 2>&1; then
		runtime_args=(--runtime=crun)
	fi

	userns_args=(--userns keep-id)
	if podman run --rm --userns=keep-id:size=65536 "${IMAGE}" /bin/true >/dev/null 2>&1 || [ "$?" -eq 127 ]; then
		userns_args=(--userns keep-id:size=65536)
	fi

	tz_args=()
	tz_zone="$(sed -n '1p' /etc/timezone 2>/dev/null || :)"
	if [ -z "${tz_zone}" ]; then
		tz_zone="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|.*/zoneinfo/||p')"
	fi
	if [ -n "${tz_zone}" ]; then
		tz_args+=(--env "TZ=${tz_zone}")
	fi

	locale_args=()
	if [ -n "${LANG:-}" ]; then
		locale_args+=(--env "LANG=${LANG}")
	fi

	theme_args=()
	for share_dir in themes icons fonts; do
		if [ -d "/usr/share/${share_dir}" ]; then
			theme_args+=(--volume "/usr/share/${share_dir}:/usr/local/share/${share_dir}:ro")
		fi
	done

	terminfo_args=()
	if [ -d /usr/share/terminfo ]; then
		terminfo_args+=(--volume "/usr/share/terminfo:/usr/local/share/terminfo:ro")
		terminfo_args+=(--env "TERMINFO_DIRS=/usr/local/share/terminfo:/usr/share/terminfo")
	fi

	prepare_xauthority
	x11_args=()
	if [ -d /tmp/.X11-unix ]; then
		x11_args+=(--volume "/tmp/.X11-unix:/tmp/.X11-unix:ro")
	fi
	x11_args+=(--volume "${APP_CACHE_DIR}/xauthority:/run/devbox-xauthority:ro")

	udev_args=()
	if [ -d /run/udev ]; then
		udev_args+=(--volume "/run/udev:/run/udev:ro")
	fi

	volume_args=()
	for dir in "${shared_dirs[@]}"; do
		volume_args+=(--volume "${dir}:${dir}:rslave")
	done

	runuser_args=()
	if [ -d "/run/user/${USER_UID}" ]; then
		runuser_args=(--volume "/run/user/${USER_UID}:/run/devbox-host-runtime:ro")
	fi

	podman create \
		--label "devbox.shared-dirs=${shared_dirs[*]}" \
		--hostname "$(uname -n)" \
		--name "${NAME}" \
		--privileged \
		--security-opt label=disable \
		--security-opt apparmor=unconfined \
		--pids-limit=-1 \
		--user root:root \
		--network host \
		--ulimit host \
		--annotation run.oci.keep_original_groups=1 \
		"${runtime_args[@]}" \
		"${userns_args[@]}" \
		--env "SHELL=$(basename "${SHELL:-bash}")" \
		--env "HOME=${HOME_DIR}" \
		--env "container=podman" \
		--env "CONTAINER_ID=${NAME}" \
		"${locale_args[@]}" \
		"${tz_args[@]}" \
		"${theme_args[@]}" \
		"${terminfo_args[@]}" \
		"${udev_args[@]}" \
		--volume /dev:/dev:rslave \
		--volume /sys:/sys:rslave \
		--volume /dev/pts \
		--volume /dev/null:/dev/ptmx \
		"${x11_args[@]}" \
		"${runuser_args[@]}" \
		"${volume_args[@]}" \
		--volume "$(realpath "${BASH_SOURCE[0]}"):/usr/bin/entrypoint:ro" \
		--entrypoint /usr/bin/entrypoint \
		"${IMAGE}" init --name "${USER_NAME}" --user "${USER_UID}" --group "${USER_GID}" --home "${HOME_DIR}"

	printf "container '%s' created. run: %s enter\n" "${NAME}" "${0##*/}"
}

enter() {
	container_status="$(podman inspect --type container --format '{{.State.Status}}' "${NAME}" 2>/dev/null || true)"
	if [ -z "${container_status}" ]; then
		printf "container '%s' does not exist yet. create it with: %s create\n" "${NAME}" "${0##*/}"
		exit 1
	fi

	prepare_xauthority

	if [ "${container_status}" != "running" ]; then
		log_timestamp="$(date -u +%FT%T).000000000+00:00"
		podman start "${NAME}" >/dev/null

		if [ "$(podman inspect --type container --format '{{.State.Status}}' "${NAME}")" != "running" ]; then
			printf "Error: could not start entrypoint.\n" >&2
			podman logs "${NAME}" >&2
			exit 1
		fi

		printf "%-40s\t" "Starting container..." >&2
		mkdir -p "${APP_CACHE_DIR}"
		rm -f "${APP_CACHE_DIR}/.${NAME}.fifo"
		mkfifo "${APP_CACHE_DIR}/.${NAME}.fifo"
		trap 'rm -f "${APP_CACHE_DIR}/.${NAME}.fifo"' EXIT

		while true; do
			if [ "$(podman inspect --type container --format '{{.State.Status}}' "${NAME}")" != "running" ]; then
				printf "\nContainer Setup Failure!\n" >&2
				exit 1
			fi

			podman logs --since "${log_timestamp}" -f "${NAME}" > "${APP_CACHE_DIR}/.${NAME}.fifo" 2>&1 &
			logs_pid="$!"

			while IFS= read -r line; do
				case "${line}" in
					"+"*)
						;;
					"Error:"*)
						printf "\033[31m %s\n\033[0m" "${line}" >&2
						exit 1
						;;
					"Warning:"*)
						printf "\n\033[33m %s\033[0m" "${line}" >&2
						;;
					"devbox:"*)
						current_line="$(printf '%s' "${line}" | cut -d' ' -f2-)"
						printf "\033[32m [ OK ]\n\033[0m%-40s\t" "${current_line}" >&2
						;;
					"container_setup_done"*)
						printf "\033[32m [ OK ]\n\033[0m" >&2
						kill "${logs_pid}" >/dev/null 2>&1
						break 2
						;;
					*)
						;;
				esac
			done < "${APP_CACHE_DIR}/.${NAME}.fifo"
		done

		rm -f "${APP_CACHE_DIR}/.${NAME}.fifo"
		printf "\nContainer Setup Complete!\n" >&2
	fi

	exec_args=(--interactive --detach-keys= "--user=${USER_NAME}")

	if [ -t 0 ] && [ -t 1 ]; then
		exec_args+=(--tty)
	fi

	shared_dirs="$(podman inspect --type container --format '{{index .Config.Labels "devbox.shared-dirs"}}' "${NAME}" 2>/dev/null || true)"
	in_shared=0
	for dir in ${shared_dirs}; do
		case "${PWD}/" in
			"${dir}/"*) in_shared=1 ;;
		esac
	done

	if [ "${in_shared}" -eq 1 ]; then
		workdir="${PWD}"
	else
		workdir="${HOME_DIR}"
	fi
	exec_args+=(--workdir "${workdir}" "--env=PWD=${workdir}" "--env=CONTAINER_ID=${NAME}")

	for env_var in TERM COLORTERM LANG LANGUAGE LC_ALL LC_CTYPE LC_MESSAGES DISPLAY WAYLAND_DISPLAY XDG_RUNTIME_DIR; do
		if env_value="$(printenv "${env_var}" 2>/dev/null)" && [ -n "${env_value}" ]; then
			exec_args+=(--env "${env_var}=${env_value}")
		fi
	done

	if [ -n "${DISPLAY:-}" ]; then
		exec_args+=(--env "XAUTHORITY=/run/devbox-xauthority")
	fi

	container_paths="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
	standard_paths="/usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin"
	for standard_path in ${standard_paths}; do
		pattern="(:|^)${standard_path}(:|$)"
		if ! printf '%s' "${PATH}" | grep -Eq "${pattern}"; then
			container_paths="${container_paths}:${standard_path}"
		fi
	done
	container_paths="${PATH}:${container_paths}"

	reordered_paths=""
	IFS_OLD="${IFS}"
	IFS=":"
	for p in ${container_paths}; do
		case "${p}" in
			/usr/local/bin|/usr/local/sbin) ;;
			/usr/bin) reordered_paths="${reordered_paths:+${reordered_paths}:}/usr/local/bin:${p}" ;;
			/usr/sbin) reordered_paths="${reordered_paths:+${reordered_paths}:}/usr/local/sbin:${p}" ;;
			*) reordered_paths="${reordered_paths:+${reordered_paths}:}${p}" ;;
		esac
	done
	IFS="${IFS_OLD}"

	for lp in /usr/local/bin /usr/local/sbin; do
		pattern="(:|^)${lp}(:|$)"
		if ! printf '%s' "${reordered_paths}" | grep -Eq "${pattern}"; then
			reordered_paths="${lp}:${reordered_paths}"
		fi
	done
	exec_args+=(--env "PATH=${reordered_paths}")

	container_paths="${XDG_DATA_DIRS:-}"
	for standard_path in /usr/local/share /usr/share; do
		pattern="(:|^)${standard_path}(:|$)"
		if [ -z "${container_paths}" ]; then
			container_paths="${standard_path}"
		elif ! printf '%s' "${container_paths}" | grep -Eq "${pattern}"; then
			container_paths="${container_paths}:${standard_path}"
		fi
	done
	exec_args+=(--env "XDG_DATA_DIRS=${container_paths}")

	exec_args+=(--env "XDG_CACHE_HOME=${HOME_DIR}/.cache" --env "XDG_CONFIG_HOME=${HOME_DIR}/.config" --env "XDG_DATA_HOME=${HOME_DIR}/.local/share" --env "XDG_STATE_HOME=${HOME_DIR}/.local/state")

	container_paths="${XDG_CONFIG_DIRS:-}"
	for standard_path in /etc/xdg; do
		pattern="(:|^)${standard_path}(:|$)"
		if [ -z "${container_paths}" ]; then
			container_paths="${standard_path}"
		elif ! printf '%s' "${container_paths}" | grep -Eq "${pattern}"; then
			container_paths="${container_paths}:${standard_path}"
		fi
	done
	exec_args+=(--env "XDG_CONFIG_DIRS=${container_paths}")

	if [ "$#" -eq 0 ]; then
		podman exec "${exec_args[@]}" "${NAME}" /bin/sh -c "\$(getent passwd '${USER_NAME}' | cut -f 7 -d :) -l"
	else
		podman exec "${exec_args[@]}" "${NAME}" "$@"
	fi
}

completion_cmd() {
	case "${1:-}" in
		bash)
			cat <<'EOF'
_devbox_complete() {
	local cur i has_shared=0
	cur="${COMP_WORDS[COMP_CWORD]}"

	if [ "${COMP_CWORD}" -eq 1 ]; then
		COMPREPLY=($(compgen -W "create enter rm install uninstall" -- "${cur}"))
		return 0
	fi

	if [ "${COMP_WORDS[1]}" != "create" ]; then
		return 0
	fi

	for ((i = 2; i < COMP_CWORD; i++)); do
		if [ "${COMP_WORDS[i]}" = "--shared-dirs" ]; then
			has_shared=1
		fi
	done

	if [ "${has_shared}" -eq 1 ] && [[ "${cur}" != -* ]]; then
		COMPREPLY=($(compgen -d -- "${cur}"))
	elif [ "${has_shared}" -eq 0 ]; then
		COMPREPLY=($(compgen -W "--shared-dirs" -- "${cur}"))
	fi
}
complete -F _devbox_complete devbox
EOF
			;;
		zsh)
			cat <<'EOF'
_devbox_complete() {
	local -a subcmds
	local has_shared=0 i
	subcmds=(create enter rm install uninstall)

	if [ "${CURRENT}" -eq 2 ]; then
		compadd -- "${subcmds[@]}"
		return 0
	fi

	[ "${words[2]}" = "create" ] || return 0

	for ((i = 3; i < CURRENT; i++)); do
		[ "${words[i]}" = "--shared-dirs" ] && has_shared=1
	done

	if [ "${has_shared}" -eq 1 ]; then
		_files -/
	else
		compadd -- "--shared-dirs"
	fi
}

if ! command -v compdef >/dev/null 2>&1; then
	autoload -Uz compinit
	compinit -i
fi
compdef _devbox_complete devbox
EOF
			;;
		fish)
			cat <<'EOF'
complete -c devbox -f
complete -c devbox -n __fish_use_subcommand -a create -d 'Create the devbox container'
complete -c devbox -n __fish_use_subcommand -a enter -d 'Enter the devbox container'
complete -c devbox -n __fish_use_subcommand -a rm -d 'Remove the devbox container'
complete -c devbox -n __fish_use_subcommand -a install -d 'Install the devbox command'
complete -c devbox -n __fish_use_subcommand -a uninstall -d 'Uninstall the devbox command'
complete -c devbox -n '__fish_seen_subcommand_from create' -l shared-dirs -r -a '(__fish_complete_directories)'
EOF
			;;
		*)
			printf 'usage: %s __complete <bash|zsh|fish>\n' "${0##*/}" >&2
			exit 1
			;;
	esac
}

add_line() {
	file="$1"
	line="$2"
	if ! grep -qF "${line}" "${file}" 2>/dev/null; then
		printf '\n%s  # Added by devbox installer\n' "${line}" >> "${file}"
	fi
}

add_completion() {
	shell_name="$(basename "${SHELL:-bash}")"
	case "${shell_name}" in
		bash)
			add_line "${HOME}/.bashrc" 'eval "$(devbox __complete bash)"'
			;;
		zsh)
			add_line "${HOME}/.zshrc" 'eval "$(devbox __complete zsh)"'
			;;
		fish)
			mkdir -p "$(dirname "${FISH_CONF}")"
			add_line "${FISH_CONF}" 'devbox __complete fish | source'
			;;
		*)
			return 0
			;;
	esac
	printf "autocomplete configured for %s\n" "${shell_name}"
}

add_to_path() {
	case "$(basename "${SHELL:-bash}")" in
		bash)
			add_line "${HOME}/.bashrc" '[[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || export PATH="$HOME/.local/bin:$PATH"'
			printf "PATH configured in ~/.bashrc\n"
			;;
		zsh)
			add_line "${HOME}/.zshrc" '[[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || export PATH="$HOME/.local/bin:$PATH"'
			printf "PATH configured in ~/.zshrc\n"
			;;
		fish)
			mkdir -p "$(dirname "${FISH_CONF}")"
			printf 'if not contains -- $HOME/.local/bin $PATH\n    set -gx PATH $HOME/.local/bin $PATH\nend\n' > "${FISH_CONF}"
			printf "PATH configured in %s\n" "${FISH_CONF}"
			;;
		*)
			printf "add it to your PATH manually: export PATH=\"%s:\$PATH\"\n" "${BIN_DIR}"
			return 0
			;;
	esac
}

remove_from_path() {
	for file in "${HOME}/.bashrc" "${HOME}/.zshrc"; do
		if [ -f "${file}" ]; then
			sed -i '/# Added by devbox installer/d' "${file}"
		fi
	done
	rm -f "${FISH_CONF}"
}

install_cmd() {
	mkdir -p "${BIN_DIR}"
	if [ "$(realpath "${BASH_SOURCE[0]}")" != "${INSTALL_PATH}" ]; then
		cp "${BASH_SOURCE[0]}" "${INSTALL_PATH}"
	fi
	chmod +x "${INSTALL_PATH}"
	printf "'devbox' installed at %s\n" "${INSTALL_PATH}"
	case ":${PATH}:" in
		*":${BIN_DIR}:"*) ;;
		*) add_to_path ;;
	esac
	add_completion
	printf "open a new shell to use the command\n"
}

uninstall_cmd() {
	rm -f "${INSTALL_PATH}"
	remove_from_path
	printf "'devbox' removed from %s\n" "${INSTALL_PATH}"
}

case "${1:-}" in
	init)
		shift
		container_init "$@"
		;;
	install)
		shift
		install_cmd
		;;
	uninstall)
		shift
		uninstall_cmd
		;;
	__complete)
		shift
		completion_cmd "$@"
		;;
	create)
		shift
		create "$@"
		;;
	enter)
		shift
		enter "$@"
		;;
	rm)
		shift
		if container_exists; then
			podman rm -f --volumes "${NAME}" >/dev/null
			printf "%s container removed\n" "${NAME}"
		else
			printf "container '%s' does not exist\n" "${NAME}" >&2
			exit 1
		fi
		;;
	*)
		usage
		exit 1
		;;
esac

