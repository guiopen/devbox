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

HOST_MOUNTS="
	/etc/host.conf
	/etc/machine-id
	/media
	/mnt
	/run/libvirt
	/run/media
	/run/netconfig/
	/run/systemd/journal
	/run/systemd/resolve/
	/run/systemd/seats
	/run/systemd/sessions
	/run/systemd/users
	/run/udev
	/var/lib/libvirt
	/var/mnt"

HOST_MOUNTS_RO="
	/etc/localtime
	/var/lib/systemd/coredump
	/var/log/journal"

HOST_WATCH="
	/etc/hostname
	/etc/hosts
	/etc/localtime
	/etc/resolv.conf"

usage() {
	printf 'usage: %s <create|enter|rm|install|uninstall> [command...]\n' "${0##*/}"
	printf '  create     create the %s container (integrated Ubuntu 26.04, without your home directory)\n' "${NAME}"
	printf '  enter      enter the container (GUI, audio, USB and SSH agent integrated)\n'
	printf '  rm         remove the container (everything inside it is lost)\n'
	printf '  install    copy this script to %s and make it available as "devbox"\n' "${INSTALL_PATH}"
	printf '  uninstall  remove the installed "devbox"\n'
	printf '\ncreate options:\n'
	printf '  --shared-dirs DIR [DIR...]  share host directories at the same path inside the container\n'
}

container_exists() {
	podman container exists "${NAME}" 2>/dev/null
}

_db_get_locked_mount_flags() {
	src="$1"
	prev=""
	locked_flags=""

	if ! command -v findmnt >/dev/null 2>&1; then
		return 0
	fi

	if ! ls "${src}" >/dev/null 2>&1; then
		return 0
	fi

	while true; do
		flags="$(findmnt --noheadings --output OPTIONS --target "${src}" 2>/dev/null || :)"
		if [ -n "${flags}" ]; then
			break
		fi
		prev="${src}"
		src="$(dirname "${src}")"
		[ "${src}" = "${prev}" ] && return 1
	done

	for flag in nodev noexec nosuid; do
		if printf '%s' "${flags}" | grep -q "${flag}"; then
			locked_flags="${locked_flags:+${locked_flags},}${flag}"
		fi
	done

	printf '%s' "${locked_flags}"
}

_db_init_readlink() {
	ls -l "${1}" | grep -Eo '\->.*' | cut -d' ' -f2- | sed 's|\.\./|/|g'
}

_db_mount_bind() {
	source_dir="$1"
	target_dir="$2"
	mount_flags=""
	if [ "$#" -gt 2 ]; then
		mount_flags="$3"
	fi

	if [ -L "${source_dir}" ]; then
		source_dir="$(_db_init_readlink "${source_dir}")"
		if ! printf '%s' "${source_dir}" | grep -q "/run/host"; then
			source_dir="/run/host${source_dir}"
		fi
	fi

	if [ ! -d "${source_dir}" ] && [ ! -f "${source_dir}" ]; then
		return 0
	fi

	if [ -e "${target_dir}" ] && findmnt "${target_dir}" >/dev/null 2>&1; then
		umount "${target_dir}"
	fi

	if [ -L "${target_dir}" ]; then
		rm -f "${target_dir}"
	fi

	if [ -d "${source_dir}" ]; then
		if ! mkdir -p "${target_dir}"; then
			printf "Warning: cannot create mount target directory: %s\n" "${target_dir}"
			return 1
		fi
	elif [ -f "${source_dir}" ]; then
		if [ ! -d "$(dirname "${target_dir}")" ]; then
			mkdir -p "$(dirname "${target_dir}")"
		fi
		if ! touch "${target_dir}"; then
			printf "Warning: cannot create mount target file: %s\n" "${target_dir}"
			return 1
		fi
	fi

	if [ "${mount_flags}" = "" ]; then
		if ! mount --rbind "${source_dir}" "${target_dir}"; then
			printf "Warning: failed to bind mount %s to %s\n" "${source_dir}" "${target_dir}"
			return 1
		fi
		if ! mount --make-rslave "${target_dir}"; then
			printf "Warning: failed to make rslave to %s\n" "${target_dir}"
			return 1
		fi
	elif ! mount --rbind -o "${mount_flags}" "${source_dir}" "${target_dir}"; then
		printf "Warning: failed to bind mount %s to %s using option %s\n" "${source_dir}" "${target_dir}" "${mount_flags}"
		return 1
	fi

	return 0
}

_db_watch_host() {
	while true; do
		for file_watch in ${HOST_WATCH}; do
			mount_source="$(findmnt -no SOURCE "${file_watch}")" || :
			if [ -n "${mount_source}" ] && ! printf '%s' "${mount_source}" | grep -q "${container_id}"; then
				file_watch_src="/run/host${file_watch}"
				if ls -l "${file_watch_src}" 2>/dev/null >/dev/null; then
					if [ -L "${file_watch_src}" ]; then
						file_watch_src="$(_db_init_readlink "/run/host${file_watch}")"
						if ! printf '%s' "${file_watch_src}" | grep -q "/run/host"; then
							file_watch_src="/run/host${file_watch_src}"
						fi
					fi
					if ! diff "${file_watch}" "${file_watch_src}" >/dev/null; then
						umount "${file_watch}" && _db_mount_bind "${file_watch_src}" "${file_watch}"
						if [ "${file_watch}" = "/etc/hostname" ]; then
							hostname "$(cat /etc/hostname)"
						fi
					fi
				fi
			fi
		done
		sleep 15
	done
}

_db_first_setup() {
	container_user_name="$1"
	container_user_uid="$2"
	container_user_gid="$3"
	container_user_home="$4"

	export DEBIAN_FRONTEND=noninteractive

	HOST_LOCALE=""
	if [ -f /run/host/etc/locale.conf ]; then
		HOST_LOCALE="$(grep -e '^LANG=' /run/host/etc/locale.conf | sed 's/LANG=//' | sed 's/"//g' | sed "s/'//g")"
	elif [ -f /run/host/etc/default/locale ]; then
		HOST_LOCALE="$(grep -e '^LANG=' /run/host/etc/default/locale | sed 's/LANG=//' | sed 's/"//g')"
	fi
	if [ -z "${HOST_LOCALE}" ] || [ "${HOST_LOCALE}" = "C.UTF-8" ]; then
		HOST_LOCALE="en_US.UTF-8"
	fi

	mkdir -p /etc/dpkg/dpkg.cfg.d
	printf "" > /etc/dpkg/dpkg.cfg.d/00_distrobox
	for net_mount in ${HOST_MOUNTS_RO} ${HOST_MOUNTS}; do
		printf "path-exclude %s/*\n" "${net_mount}" >> /etc/dpkg/dpkg.cfg.d/00_distrobox
	done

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

	mount --make-rshared /

	printf "devbox: Setting up read-only mounts...\n"
	for host_mount_ro in ${HOST_MOUNTS_RO}; do
		locked_flags="$(_db_get_locked_mount_flags "/run/host${host_mount_ro}")"
		if ! _db_mount_bind "/run/host${host_mount_ro}" "${host_mount_ro}" "ro${locked_flags:+,${locked_flags}}"; then
			if [ -f "/run/host${host_mount_ro}" ]; then
				rm -f "${host_mount_ro}" && cp -f "/run/host${host_mount_ro}" "${host_mount_ro}"
			fi
		fi
	done

	printf "devbox: Setting up read-write mounts...\n"
	for host_mount in ${HOST_MOUNTS}; do
		if ! _db_mount_bind "/run/host${host_mount}" "${host_mount}"; then
			printf "Warning: Cannot bind mount %s to /run/host%s\n" "${host_mount}" "${host_mount}"
		fi
	done

	printf "devbox: Setting up host's sockets integration...\n"
	host_sockets="$(find /run/host/run \
		-xdev \
		-path /run/host/run/media -prune -o \
		-path /run/host/run/timeshift -prune -o \
		-name 'user' -prune -o \
		-name 'bees' -prune -o \
		-name 'nscd' -prune -o \
		-name 'schroot' -prune -o \
		-name 'system_bus_socket' -prune -o \
		-name 'io.systemd.Multiplexer' -prune -o \
		-name 'io.systemd.DropIn' -prune -o \
		-name 'io.systemd.NameServiceSwitch' -prune -o \
		-type s -print \
		2>/dev/null || :)"

	for host_socket in ${host_sockets}; do
		container_socket="${host_socket#/run/host}"
		if [ ! -S "${container_socket}" ] && [ ! -L "${container_socket}" ]; then
			rm -f "${container_socket}"
			mkdir -p "$(dirname "${container_socket}")"
			if ! ln -s "${host_socket}" "${container_socket}"; then
				printf "Warning: Cannot link socket %s to %s\n" "${host_socket}" "${container_socket}"
			fi
		fi
	done

	printf "devbox: Integrating host's themes, icons, fonts...\n"
	if ! _db_mount_bind "/run/host/usr/share/themes" "/usr/local/share/themes"; then
		printf "Warning: Cannot bind mount /run/host/usr/share/themes to /usr/local/share/themes\n"
	fi
	if ! _db_mount_bind "/run/host/usr/share/icons" "/usr/local/share/icons"; then
		printf "Warning: Cannot bind mount /run/host/usr/share/icons to /usr/local/share/icons\n"
	fi
	if ! _db_mount_bind "/run/host/usr/share/fonts" "/usr/local/share/fonts"; then
		printf "Warning: Cannot bind mount /run/host/usr/share/fonts to /usr/local/share/fonts\n"
	fi

	printf "container_setup_done\n"
	set +x

	container_id="${CONTAINER_ID:-}"
	if [ -e /run/.containerenv ]; then
		. /run/.containerenv
		container_id="${id:-${container_id}}"
	fi

	_db_watch_host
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

	host_args=()
	if podman info 2>/dev/null | grep -q runc; then
		for rootdir in /*; do
			if [ -L "${rootdir}" ]; then
				continue
			fi
			if findmnt --notruncate --noheadings --list --output OPTIONS --target "${rootdir}" | tr ',' '\n' | grep -q "^ro$"; then
				host_args+=(--volume "${rootdir}:/run/host${rootdir}:ro,rslave")
			else
				host_args+=(--volume "${rootdir}:/run/host${rootdir}:rslave")
			fi
		done
	else
		host_args=(--volume "/:/run/host/:rslave")
	fi

	selinux_args=()
	if [ -e /sys/fs/selinux ]; then
		selinux_args=(--volume /sys/fs/selinux)
	fi

	shm_args=()
	if [ -L /dev/shm ]; then
		shm_args=(--volume "$(realpath /dev/shm):$(realpath /dev/shm)")
	fi

	rhel_args=()
	for rhel_file in "/etc/pki/entitlement/:/run/secrets/etc-pki-entitlement:ro" "/etc/rhsm/:/run/secrets/rhsm:ro" "/etc/yum.repos.d/redhat.repo:/run/secrets/redhat.repo:ro"; do
		if [ -e "${rhel_file%%:*}" ]; then
			rhel_args+=(--volume "${rhel_file}")
		fi
	done

	varhome_args=()
	if [ "${HOME_DIR}" != "/var/home/${USER_NAME}" ] && [ -d "/var/home/${USER_NAME}" ]; then
		varhome_args=(--volume "/var/home/${USER_NAME}:/var/home/${USER_NAME}:rslave")
	fi

	net_args=()
	for net_file in /etc/hosts /etc/resolv.conf; do
		if [ -e "${net_file}" ]; then
			net_args+=(--volume "${net_file}:${net_file}:ro")
		fi
	done
	if [ -e /etc/hostname ]; then
		net_args+=(--volume "/etc/hostname:/etc/hostname:ro")
	fi

	volume_args=()
	for dir in "${shared_dirs[@]}"; do
		volume_args+=(--volume "${dir}:${dir}:rslave")
	done

	runuser_args=()
	if [ -d "/run/user/${USER_UID}" ]; then
		runuser_args=(--volume "/run/user/${USER_UID}:/run/user/${USER_UID}:rslave")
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
		--ipc host \
		--network host \
		--pid host \
		--ulimit host \
		--annotation run.oci.keep_original_groups=1 \
		"${runtime_args[@]}" \
		"${userns_args[@]}" \
		--env "SHELL=$(basename "${SHELL:-bash}")" \
		--env "HOME=${HOME_DIR}" \
		--env "container=podman" \
		--env "TERMINFO_DIRS=/usr/share/terminfo:/run/host/usr/share/terminfo" \
		--env "CONTAINER_ID=${NAME}" \
		--volume /tmp:/tmp:rslave \
		"${host_args[@]}" \
		--volume /dev:/dev:rslave \
		--volume /sys:/sys:rslave \
		--volume /dev/pts \
		--volume /dev/null:/dev/ptmx \
		"${selinux_args[@]}" \
		--volume /var/log/journal \
		"${shm_args[@]}" \
		"${rhel_args[@]}" \
		"${varhome_args[@]}" \
		"${runuser_args[@]}" \
		"${net_args[@]}" \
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
		workdir="/run/host${PWD}"
	fi
	exec_args+=(--workdir "${workdir}" "--env=PWD=${workdir}" "--env=CONTAINER_ID=${NAME}")

	while IFS= read -r env_line; do
		case "${env_line}" in
			*=*) ;;
			*) continue ;;
		esac
		case "${env_line}" in
			*'"'*|*"'"*|*'`'*|*'$'*) continue ;;
		esac
		case "${env_line%%=*}" in
			CONTAINER_ID|FPATH|HOST|HOSTNAME|HOME|PATH|PROFILEREAD|PWD|SHELL|XDG_SEAT|XDG_VTNR|XDG_*_DIRS|_) continue ;;
		esac
		exec_args+=(--env "${env_line}")
	done < <(printenv)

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
