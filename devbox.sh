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
X11_STATE_DIR="${APP_CACHE_DIR}/x11"

if [ "${USER_UID}" -eq 0 ] && [ "${1:-}" != "init" ]; then
	printf 'Error: %s relies on rootless Podman and must not be run as root or via sudo.\n' "${0##*/}" >&2
	exit 1
fi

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

# Runs inside container_init only: fail-closed unmount of staging bind mounts
# so host socket directories are never left exposed to the container session.
unmount_staging() {
	staging_dir="$1"

	if ! awk -v d="${staging_dir}" '$5 == d || index($5, d "/") == 1 { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
		return 0
	fi

	umount_err=""
	if ! umount_err="$(umount -R "${staging_dir}" 2>&1)" && ! umount_err="$(umount -l "${staging_dir}" 2>&1)"; then
		printf "Error: failed to unmount %s (%s); refusing to continue with host sockets exposed\n" "${staging_dir}" "${umount_err//$'\n'/ }"
		exit 1
	fi

	if awk -v d="${staging_dir}" '$5 == d || index($5, d "/") == 1 { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
		printf "Error: %s is still mounted after umount; refusing to continue with host sockets exposed\n" "${staging_dir}"
		exit 1
	fi

	rmdir "${staging_dir}" 2>/dev/null || :
}

x11_free_display() {
	for ((n = 10; n <= 99; n++)); do
		if [ ! -e "/tmp/.X11-unix/X${n}" ] && [ ! -e "/tmp/.X${n}-lock" ]; then
			printf '%s' "${n}"
			return 0
		fi
	done
	return 1
}

# Stops the isolated X11 server and clears its state files without deleting
# ${X11_STATE_DIR} itself, preserving the inode bind-mounted into the container.
stop_isolated_x11() {
	if [ ! -d "${X11_STATE_DIR}" ]; then
		return 0
	fi

	x11_backend="$(cat "${X11_STATE_DIR}/backend" 2>/dev/null || :)"
	x11_display_num="$(cat "${X11_STATE_DIR}/display" 2>/dev/null || :)"
	x11_state_pid="$(cat "${X11_STATE_DIR}/pid" 2>/dev/null || :)"

	case "${x11_display_num}" in
		""|*[!0-9]*) x11_display_num="" ;;
	esac

	case "${x11_backend}" in
		xpra)
			if [ -n "${x11_display_num}" ]; then
				xpra stop ":${x11_display_num}" >/dev/null 2>&1 || :
			fi
			case "${x11_state_pid}" in
				""|*[!0-9]*) ;;
				*) kill "${x11_state_pid}" 2>/dev/null || : ;;
			esac
			;;
		xwayland-satellite|Xephyr)
			case "${x11_state_pid}" in
				""|*[!0-9]*) ;;
				*) kill "${x11_state_pid}" 2>/dev/null || : ;;
			esac
			;;
	esac

	rm -f \
		"${X11_STATE_DIR}/backend" \
		"${X11_STATE_DIR}/display" \
		"${X11_STATE_DIR}/pid" \
		"${X11_STATE_DIR}/xauthority" \
		"${X11_STATE_DIR}/server.log" \
		"${X11_STATE_DIR}/attach.log"
}

# Starts or reuses a dedicated X11 server on the host so X11 apps inside the
# container never touch the host's X11/XWayland server.
ensure_isolated_x11() {
	container_running="$1"

	mkdir -p "${X11_STATE_DIR}"
	: >> "${X11_STATE_DIR}/display"

	if [ -n "${WAYLAND_DISPLAY:-}" ]; then
		if ! command -v xwayland-satellite >/dev/null 2>&1; then
			printf 'Warning: Wayland session detected but "xwayland-satellite" is not installed on the host; X11 apps will not run inside the container (native Wayland apps keep working). Install "xwayland-satellite" to enable isolated X11.\n' >&2
			: > "${X11_STATE_DIR}/display"
			return 1
		fi
		x11_backend="xwayland-satellite"
	elif [ -n "${DISPLAY:-}" ]; then
		if command -v Xephyr >/dev/null 2>&1; then
			x11_backend="Xephyr"
		elif command -v xpra >/dev/null 2>&1; then
			x11_backend="xpra"
		else
			printf 'Warning: X11 session detected but neither "Xephyr" nor "xpra" is installed on the host; X11 apps will not run inside the container. Install "xserver-xephyr" (recommended) or "xpra" to enable isolated X11.\n' >&2
			: > "${X11_STATE_DIR}/display"
			return 1
		fi
		if ! command -v xauth >/dev/null 2>&1; then
			printf 'Warning: "xauth" is required on the host to authenticate the isolated %s display; X11 apps will not run inside the container.\n' "${x11_backend}" >&2
			: > "${X11_STATE_DIR}/display"
			return 1
		fi
	else
        # Headless / non-graphical host session: only clear state if the
		# container is stopped so an active graphical session isn't broken.
		if [ "${container_running}" -eq 0 ]; then
			: > "${X11_STATE_DIR}/display"
		fi
		return 1
	fi

	x11_display_num="$(cat "${X11_STATE_DIR}/display" 2>/dev/null || :)"
	case "${x11_display_num}" in
		""|*[!0-9]*) x11_display_num="" ;;
	esac
	x11_state_backend="$(cat "${X11_STATE_DIR}/backend" 2>/dev/null || :)"

	if [ -n "${x11_display_num}" ] && [ "${x11_state_backend}" = "${x11_backend}" ] && [ -S "/tmp/.X11-unix/X${x11_display_num}" ]; then
		case "${x11_backend}" in
			xpra)
				return 0
				;;
			*)
				x11_state_pid="$(cat "${X11_STATE_DIR}/pid" 2>/dev/null || :)"
				case "${x11_state_pid}" in
					""|*[!0-9]*) ;;
					*)
						if kill -0 "${x11_state_pid}" 2>/dev/null; then
							return 0
						fi
						;;
				esac
				;;
		esac
	fi

	stop_isolated_x11
	mkdir -p "${X11_STATE_DIR}"

	if ! x11_display_num="$(x11_free_display)"; then
		printf 'Error: could not find a free X display number for the isolated X11 server\n' >&2
		: > "${X11_STATE_DIR}/display"
		return 1
	fi

	x11_auth="${X11_STATE_DIR}/xauthority"
	: > "${x11_auth}"
	chmod 0600 "${x11_auth}"
	x11_socket="/tmp/.X11-unix/X${x11_display_num}"
	x11_pid=""

	case "${x11_backend}" in
		xwayland-satellite)
			setsid xwayland-satellite ":${x11_display_num}" </dev/null >"${X11_STATE_DIR}/server.log" 2>&1 &
			x11_pid="$!"
			;;
		Xephyr)
			x11_cookie="$(mcookie 2>/dev/null || od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
			xauth -f "${x11_auth}" add ":${x11_display_num}" . "${x11_cookie}"
			setsid Xephyr ":${x11_display_num}" -screen 1280x1024 -resizeable -nolisten tcp -auth "${x11_auth}" </dev/null >"${X11_STATE_DIR}/server.log" 2>&1 &
			x11_pid="$!"
			;;
		xpra)
			x11_cookie="$(mcookie 2>/dev/null || od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
			xauth -f "${x11_auth}" add ":${x11_display_num}" . "${x11_cookie}"
			if ! XAUTHORITY="${x11_auth}" xpra start ":${x11_display_num}" --daemon=yes --xvfb="Xvfb +extension GLX +render -noreset -nolisten tcp -auth ${x11_auth}" </dev/null >"${X11_STATE_DIR}/server.log" 2>&1; then
				printf 'Error: xpra failed to start the isolated X11 server; check %s\n' "${X11_STATE_DIR}/server.log" >&2
				: > "${X11_STATE_DIR}/display"
				return 1
			fi
			;;
	esac

	wait_attempts=0
	while [ ! -S "${x11_socket}" ] && [ "${wait_attempts}" -lt 100 ]; do
		if [ -n "${x11_pid}" ] && ! kill -0 "${x11_pid}" 2>/dev/null; then
			break
		fi
		sleep 0.1
		wait_attempts=$((wait_attempts + 1))
	done

	if [ ! -S "${x11_socket}" ]; then
		printf 'Error: the isolated X11 server (%s) did not start; check %s\n' "${x11_backend}" "${X11_STATE_DIR}/server.log" >&2
		if [ -n "${x11_pid}" ]; then
			kill "${x11_pid}" 2>/dev/null || :
		fi
		: > "${X11_STATE_DIR}/display"
		return 1
	fi

	if [ "${x11_backend}" = "xpra" ]; then
		setsid xpra attach ":${x11_display_num}" </dev/null >"${X11_STATE_DIR}/attach.log" 2>&1 &
		x11_pid="$!"
	fi

	printf '%s\n' "${x11_backend}" > "${X11_STATE_DIR}/backend"
	printf '%s\n' "${x11_display_num}" > "${X11_STATE_DIR}/display"
	printf '%s\n' "${x11_pid}" > "${X11_STATE_DIR}/pid"

	if [ "${container_running}" -eq 1 ]; then
		printf 'Warning: isolated X11 server was started while the container is already running; run "podman restart %s" for the container to attach the new X11 socket.\n' "${NAME}" >&2
	fi

	return 0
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
	shell_path="$(command -v "${shell_pkg}" || printf '/bin/bash')"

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
	avail_deps="$( { apt-cache show ${deps} 2>/dev/null || true; } | grep '^Package:' | sort -u | cut -d' ' -f2- )"
	if [ -n "${avail_deps}" ]; then
		apt-get install -y ${avail_deps}
	fi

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
		useradd --uid "${container_user_uid}" --gid "${container_user_gid}" --create-home --home-dir "${container_user_home}" --shell "${shell_path}" "${container_user_name}"
	else
		if [ "${existing_user}" != "${container_user_name}" ]; then
			usermod --login "${container_user_name}" "${existing_user}"
		fi
		usermod --home "${container_user_home}" --move-home "${container_user_name}" 2>/dev/null || usermod --home "${container_user_home}" "${container_user_name}"
		if [ -n "${existing_group}" ] && [ "${existing_group}" != "${container_user_name}" ]; then
			groupmod --new-name "${container_user_name}" "${existing_group}"
		fi
	fi
	usermod --shell "${shell_path}" "${container_user_name}"

	# Chown only the home directory itself and newly copied skel entries so
	# host --shared-dirs mounted inside $HOME are never touched.
	mkdir -p "${container_user_home}"
	chown "${container_user_uid}:${container_user_gid}" "${container_user_home}"
	if [ ! -e "${container_user_home}/.bashrc" ] && [ -d /etc/skel ]; then
		for skel_item in /etc/skel/.[!.]* /etc/skel/..?* /etc/skel/*; do
			[ -e "${skel_item}" ] || continue
			skel_base="${skel_item##*/}"
			if [ ! -e "${container_user_home}/${skel_base}" ]; then
				cp -a "${skel_item}" "${container_user_home}/${skel_base}" 2>/dev/null || true
				chown -R "${container_user_uid}:${container_user_gid}" "${container_user_home}/${skel_base}" 2>/dev/null || true
			fi
		done
	fi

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

	setup_done=0
	trap 'rc=$?; if [ "${setup_done}" -eq 0 ] && [ "${rc}" -ne 0 ]; then printf "Error: container init failed (exit %d)\n" "${rc}"; fi' EXIT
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
	if ! mount -t devpts devpts -o noexec,nosuid,newinstance,ptmxmode=0666,mode=0620,gid=tty /dev/pts/; then
		printf "Error: failed to mount devpts on /dev/pts\n"
		exit 1
	fi
	if ! mount --bind /dev/pts/ptmx /dev/ptmx; then
		printf "Error: failed to bind /dev/pts/ptmx to /dev/ptmx\n"
		exit 1
	fi

	mkdir -p "/run/user/${container_user_uid}"
	chown "${container_user_uid}:${container_user_gid}" "/run/user/${container_user_uid}"
	chmod 0700 "/run/user/${container_user_uid}"

	printf "devbox: Binding host GUI/audio sockets...\n"
	host_runtime="/run/devbox-host-runtime"
	if [ -d "${host_runtime}" ]; then
		for host_socket in "${host_runtime}"/*; do
			[ -e "${host_socket}" ] || continue
			host_socket_name="${host_socket##*/}"
			case "${host_socket_name}" in
				wayland-*|pipewire-*|pulse)
					;;
				*)
					continue
					;;
			esac
			case "${host_socket_name}" in
				*.lock|pipewire-*-manager)
					continue
					;;
			esac
			target_socket="/run/user/${container_user_uid}/${host_socket_name}"
			if [ -d "${host_socket}" ]; then
				mkdir -p "${target_socket}"
			else
				: > "${target_socket}"
			fi
			if ! mount --bind "${host_socket}" "${target_socket}" 2>/dev/null; then
				printf "Warning: could not bind host socket '%s'\n" "${host_socket_name}"
			fi
		done
	fi
	unmount_staging "${host_runtime}"

	printf "devbox: Setting up isolated X11 display...\n"
	rm -f /tmp/.X11-unix/X* 2>/dev/null || :
	x11_display_num=""
	if [ -r /run/devbox-x11/display ]; then
		x11_display_num="$(cat /run/devbox-x11/display 2>/dev/null || :)"
	fi
	case "${x11_display_num}" in
		""|*[!0-9]*) x11_display_num="" ;;
	esac
	if [ -n "${x11_display_num}" ]; then
		x11_socket="/run/devbox-host-x11/X${x11_display_num}"
		if [ -S "${x11_socket}" ]; then
			mkdir -p /tmp/.X11-unix
			chmod 1777 /tmp/.X11-unix
			: > "/tmp/.X11-unix/X${x11_display_num}"
			if ! mount --bind "${x11_socket}" "/tmp/.X11-unix/X${x11_display_num}" 2>/dev/null; then
				printf "Warning: could not bind isolated X11 socket :%s\n" "${x11_display_num}"
			fi
		else
			printf "Warning: isolated X11 socket :%s not found on host\n" "${x11_display_num}"
		fi
	fi
	unmount_staging /run/devbox-host-x11

	setup_done=1
	printf "container_setup_done\n"
	set +x

	trap 'exit 0' TERM INT
	sleep infinity &
	wait "$!"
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

	normalized_dirs=()
	if [ "${#shared_dirs[@]}" -gt 0 ]; then
		for dir in "${shared_dirs[@]}"; do
			if [ ! -d "${dir}" ]; then
				printf 'shared dir does not exist: %s\n' "${dir}" >&2
				exit 1
			fi
			if ! normalized_dir="$(realpath -- "${dir}")"; then
				printf 'failed to resolve shared dir: %s\n' "${dir}" >&2
				exit 1
			fi
			case "${normalized_dir}" in
				*[[:space:]]*)
					printf 'shared dirs containing whitespace are not supported: %s\n' "${normalized_dir}" >&2
					exit 1
					;;
				*:*)
					printf 'shared dirs containing ":" are not supported: %s\n' "${normalized_dir}" >&2
					exit 1
					;;
			esac
			normalized_dirs+=("${normalized_dir}")
		done
	fi
	if [ "${#normalized_dirs[@]}" -gt 0 ]; then
		shared_dirs=("${normalized_dirs[@]}")
	else
		shared_dirs=()
	fi

	if container_exists; then
		printf "container '%s' already exists (use enter; or rm before recreating)\n" "${NAME}"
		return 0
	fi

	if ! command -v pasta >/dev/null 2>&1; then
		printf 'Error: "pasta" is required for isolated bidirectional localhost networking. Install the "passt" package and retry.\n' >&2
		exit 1
	fi

	pasta_opts="-t,auto,-u,auto,-T,auto,-U,auto"
	if pasta --help 2>&1 | grep -q -- '--host-lo-to-ns-lo'; then
		pasta_opts="${pasta_opts},--host-lo-to-ns-lo"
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

	udev_args=()
	if [ -d /run/udev ]; then
		udev_args+=(--volume "/run/udev:/run/udev:ro")
	fi

    input_mask_args=()
	if [ -d /dev/input ]; then
		input_mask_args=(--tmpfs /dev/input:ro,noexec,nosuid,nodev,notmpcopyup)
	fi

	volume_args=()
	if [ "${#shared_dirs[@]}" -gt 0 ]; then
		for dir in "${shared_dirs[@]}"; do
			volume_args+=(--volume "${dir}:${dir}:rslave")
		done
	fi

	# Staging view of host runtime dir: entrypoint binds only allowed sockets
	# and unmounts fail-closed before any interactive session starts.
	runuser_args=()
	if [ -d "/run/user/${USER_UID}" ]; then
		runuser_args=(--volume "/run/user/${USER_UID}:/run/devbox-host-runtime:ro")
	fi

	# Keep a stable copy of the entrypoint so moving/deleting the original
	# script never breaks container startup.
	entrypoint_cache="${APP_CACHE_DIR}/entrypoint"
	mkdir -p "${APP_CACHE_DIR}"
	cp -- "$(realpath -- "${BASH_SOURCE[0]}")" "${entrypoint_cache}"
	chmod 0755 "${entrypoint_cache}"

	# Isolated X11 state (display number + cookie) and staging view of X11 sockets.
	mkdir -p "${X11_STATE_DIR}"
	: >> "${X11_STATE_DIR}/display"
	x11_state_args=(--volume "${X11_STATE_DIR}:/run/devbox-x11:ro")

	if [ ! -d /tmp/.X11-unix ]; then
		mkdir -p /tmp/.X11-unix
		chmod 1777 /tmp/.X11-unix
	fi
	x11_staging_args=(--volume "/tmp/.X11-unix:/run/devbox-host-x11:ro")

	shared_dirs_label="${shared_dirs[*]:-}"

	# --cap-add=SYS_ADMIN replaces --privileged so seccomp stays enabled;
	# CAP_SYS_ADMIN is dropped from the bounding set on every "enter" session.
	# label=disable is kept for SELinux hosts (harmless no-op elsewhere).
	podman create \
		--label "devbox.shared-dirs=${shared_dirs_label}" \
		--hostname "$(uname -n)" \
		--name "${NAME}" \
		--cap-add=SYS_ADMIN \
		--security-opt label=disable \
		--pids-limit=-1 \
		--user root:root \
		--network="pasta:${pasta_opts}" \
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
		"${input_mask_args[@]}" \
		--volume /sys:/sys:ro,rslave \
		--volume /dev/pts \
		--volume /dev/null:/dev/ptmx \
		"${x11_staging_args[@]}" \
		"${x11_state_args[@]}" \
		"${runuser_args[@]}" \
		"${volume_args[@]}" \
		--volume "${entrypoint_cache}:/usr/bin/entrypoint:ro" \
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

	container_running=0
	if [ "${container_status}" = "running" ]; then
		container_running=1
	fi

	x11_ready=0
	if ensure_isolated_x11 "${container_running}"; then
		x11_ready=1
	fi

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
						kill "${logs_pid}" >/dev/null 2>&1 || :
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
						kill "${logs_pid}" >/dev/null 2>&1 || :
						break 2
						;;
					*)
						;;
				esac
			done < "${APP_CACHE_DIR}/.${NAME}.fifo"
		done

		rm -f "${APP_CACHE_DIR}/.${NAME}.fifo"
		trap - EXIT
		printf "\nContainer Setup Complete!\n" >&2
	fi

	# Enter as container root only long enough for setpriv to permanently drop
	# CAP_SYS_ADMIN from the bounding set (preventing "sudo umount /dev/input")
	# before switching to the unprivileged user while preserving hardware groups.
	exec_args=(--interactive --detach-keys= --user=root)

	if [ -t 0 ] && [ -t 1 ]; then
		exec_args+=(--tty)
	fi

	shared_dirs_str="$(podman inspect --type container --format '{{index .Config.Labels "devbox.shared-dirs"}}' "${NAME}" 2>/dev/null || true)"
	in_shared=0
	for dir in ${shared_dirs_str}; do
		if [ "${dir}" = "/" ]; then
			in_shared=1
		else
			case "${PWD}/" in
				"${dir}/"*) in_shared=1 ;;
			esac
		fi
	done

	if [ "${in_shared}" -eq 1 ]; then
		workdir="${PWD}"
	else
		workdir="${HOME_DIR}"
	fi
	exec_args+=(
		--workdir "${workdir}"
		"--env=PWD=${workdir}"
		"--env=HOME=${HOME_DIR}"
		"--env=USER=${USER_NAME}"
		"--env=LOGNAME=${USER_NAME}"
		"--env=CONTAINER_ID=${NAME}"
		"--env=XDG_RUNTIME_DIR=/run/user/${USER_UID}"
		"--env=PATH=${HOME_DIR}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
		"--env=XDG_DATA_DIRS=/usr/local/share:/usr/share"
		"--env=XDG_CONFIG_DIRS=/etc/xdg"
		"--env=XDG_CACHE_HOME=${HOME_DIR}/.cache"
		"--env=XDG_CONFIG_HOME=${HOME_DIR}/.config"
		"--env=XDG_DATA_HOME=${HOME_DIR}/.local/share"
		"--env=XDG_STATE_HOME=${HOME_DIR}/.local/state"
	)

	for env_var in TERM COLORTERM LANG LANGUAGE LC_ALL LC_CTYPE LC_MESSAGES WAYLAND_DISPLAY; do
		if env_value="$(printenv "${env_var}" 2>/dev/null)" && [ -n "${env_value}" ]; then
			exec_args+=(--env "${env_var}=${env_value}")
		fi
	done

    if [ "${x11_ready}" -eq 1 ]; then
		x11_display_num="$(cat "${X11_STATE_DIR}/display" 2>/dev/null || :)"
		case "${x11_display_num}" in
			""|*[!0-9]*) ;;
			*)
				exec_args+=(--env "DISPLAY=:${x11_display_num}")
				if [ -s "${X11_STATE_DIR}/xauthority" ]; then
					exec_args+=(--env "XAUTHORITY=/run/devbox-x11/xauthority")
				fi
				;;
		esac
	fi

	setpriv_args=(
		setpriv
		--bounding-set -sys_admin
		--inh-caps -sys_admin
		--ambient-caps -sys_admin
		--reuid="${USER_UID}"
		--regid="${USER_GID}"
		--keep-groups
		--
	)

	if [ "$#" -eq 0 ]; then
		podman exec "${exec_args[@]}" "${NAME}" "${setpriv_args[@]}" \
			/bin/sh -c 'exec "$(getent passwd "$1" | cut -f 7 -d :)" -l' _ "${USER_NAME}"
	else
		podman exec "${exec_args[@]}" "${NAME}" "${setpriv_args[@]}" "$@"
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
	if [ "$(realpath -- "${BASH_SOURCE[0]}")" != "${INSTALL_PATH}" ]; then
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
		if [ "${container:-}" != "podman" ]; then
			printf 'Error: "init" is an internal entrypoint command and must not be run on the host.\n' >&2
			exit 1
		fi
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
			stop_isolated_x11
			podman rm -f --volumes "${NAME}" >/dev/null
			rm -f "${APP_CACHE_DIR}/.${NAME}.fifo" "${APP_CACHE_DIR}/entrypoint"
			rm -rf "${X11_STATE_DIR}"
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