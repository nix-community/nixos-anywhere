#!/usr/bin/env bash
set -euo pipefail

here=$(dirname "${BASH_SOURCE[0]}")
flake=""
flakeAttr=""
kexecUrl=""
forceKexec=false
kexecExtraFlags=""
sshStoreSettings="compress=true"
enableDebug=""
nixBuildFlags=()
diskoAttr=""
diskoScript=""
diskoMode=""
diskoDeps=y
nixosSystem=""
extraFiles=""
vmTest="n"
nixOptions=(
  --extra-experimental-features 'nix-command flakes'
  "--no-write-lock-file"
)
SSH_PRIVATE_KEY=${SSH_PRIVATE_KEY-}
machineSubstituters="y"

declare -A phases
phases[kexec]=1
phases[disko]=1
phases[install]=1
phases[reboot]=1

hardwareConfigBackend=none
hardwareConfigPath=
sshPrivateKeyFile=
if [ -t 0 ]; then # stdin is a tty, we allow interactive input to ssh i.e. passwords
  sshTtyParam="-t"
else
  sshTtyParam="-T"
fi
sshConnection=
postKexecSshPort=22
buildOnRemote=n
buildOn=auto
envPassword=n

# Facts set by get-facts.sh
isOs=
isArch=
isInstaller=
isContainer=
isRoot=
hasIpv6Only=
hasTar=
hasCpio=
hasSudo=
hasDoas=
hasWget=
hasCurl=
hasSetsid=
hasNixOSFacter=
hasRsync=

kexecUploadRetries=5
kexecUploadWait=300
kexecNoResume=n

tempDir=$(mktemp -d)
trap 'rm -rf "$tempDir"' EXIT
mkdir -p "$tempDir"

declare -A diskEncryptionKeys=()
declare -A extraFilesOwnership=()
declare -a nixCopyOptions=()
declare -a sshArgs=("-o" "IdentitiesOnly=yes" "-i" "$tempDir/nixos-anywhere" "-o" "UserKnownHostsFile=/dev/null" "-o" "StrictHostKeyChecking=no")

breakpoint() {
  (
    set +x
    echo "Breakpoint reached at line ${BASH_LINENO[0]}."

    # Create a temporary directory for debug files
    debugTmpDir=$(mktemp -d /tmp/nixos-anywhere-debug.XXXXXX)
    chmod 700 "$debugTmpDir" # Secure the directory

    # Set up cleanup trap
    # shellcheck disable=SC2064
    trap "rm -rf \"$debugTmpDir\"" EXIT

    # Save all variables (local and exported) to a file
    (
      set -o posix
      set
    ) >"$debugTmpDir/debug_vars.sh"

    # Create the rcfile with explicit terminal handling
    cat >"$debugTmpDir/debug_rcfile.sh" <<EOF
# Source all variables
set +o posix
source "$debugTmpDir/debug_vars.sh"

# Force output to terminal
exec 2>/dev/tty
exec 1>/dev/tty
exec 0</dev/tty

# Show some helpful info
echo "Debug shell started. All variables from parent scope are available."
echo "Example: echo \\\$tempDir"
echo "Type 'exit' to continue execution."

# Set a nice prompt
PS1="[DEBUG]> "
EOF

    echo "Variables saved to $debugTmpDir/debug_vars.sh"
    echo "Starting debug shell (redirecting to /dev/tty for interactivity)..."

    # Start an interactive shell with explicit terminal redirection
    bash --rcfile "$debugTmpDir/debug_rcfile.sh" </dev/tty >/dev/tty 2>&1
  )
}

showUsage() {
  cat <<USAGE
Usage: nixos-anywhere [options] [<ssh-host>]

Options:

* -f, --flake <flake_uri>
  set the flake to install the system from. i.e.
  nixos-anywhere --flake .#mymachine
  Also supports variants:
  nixos-anywhere --flake .#nixosConfigurations.mymachine.config.virtualisation.vmVariant
* --target-host <ssh-host>
  set the SSH target host to deploy onto.
* -i <identity_file>
  selects which SSH private key file to use.
* -p, --ssh-port <ssh_port>
  set the ssh port to connect with
* --ssh-option <ssh_option>
  set one ssh option, no need for the '-o' flag, can be repeated.
  for example: '--ssh-option UserKnownHostsFile=./known_hosts'
* -L, --print-build-logs
  print full build logs
* --env-password
  set a password used by ssh-copy-id, the password should be set by
  the environment variable SSHPASS
* -s, --store-paths <disko-script> <nixos-system>
  set the store paths to the disko-script and nixos-system directly
  if this is given, flake is not needed
* --kexec <path>
  use another kexec tarball to bootstrap NixOS
* --force-kexec
  don't check if we're in the installer, run kexec anyway
* --kexec-extra-flags
  extra flags to add into the call to kexec, e.g. "--no-sync"
* --kexec-upload-retries <n>
  how often to retry an interrupted upload of a local --kexec tarball (default 5)
* --kexec-upload-wait <seconds>
  seconds to wait for ssh to come back between upload retries (default 300)
* --kexec-no-resume
  always re-upload a local --kexec tarball from scratch instead of resuming
* --ssh-store-setting <key> <value>
  ssh store settings appended to the store URI, e.g. "compress true". <value> needs to be URI encoded.
* --post-kexec-ssh-port <ssh_port>
  after kexec is executed, use a custom ssh port to connect. Defaults to 22
* --copy-host-keys
  copy over existing /etc/ssh/ssh_host_* host keys to the installation
* --extra-files <path>
  contents of local <path> are recursively copied to the root (/) of the new NixOS installation. Existing files are overwritten
  Copied files will be owned by root unless specified by --chown option. See documentation for details.
* --chown <path> <ownership>
  change ownership of <path> recursively. Recommended to use uid:gid as opposed to username:groupname for ownership.
  Option can be specified more than once.
* --disk-encryption-keys <remote_path> <local_path>
  copy the contents of the file or pipe in local_path to remote_path in the installer environment,
  after kexec but before installation. Can be repeated.
* --no-substitute-on-destination
  disable passing --substitute-on-destination to nix-copy
  implies --no-use-machine-substituters
* --no-use-machine-substituters
  don't copy the substituters from the machine to be installed into the installer environment
* --debug
  enable debug output
* --show-trace
  show nix build traces
* --option <key> <value>
  nix option to pass to every nix related command
* --from <store-uri>
  URL of the source Nix store to copy the nixos and disko closure from
* --build-on-remote
  build the closure on the remote machine instead of locally and copy-closuring it
* --vm-test
  build the system and test the disk configuration inside a VM without installing it to the target.
* --generate-hardware-config nixos-facter|nixos-generate-config <path>
  generate a hardware-configuration.nix file using the specified backend and write it to the specified path.
  The backend can be either 'nixos-facter' or 'nixos-generate-config'.
* --phases
  comma separated list of phases to run. Default is: kexec,disko,install,reboot
  kexec: kexec into the nixos installer
  disko: first unmount and destroy all filesystems on the disks we want to format, then run the create and mount mode
  install: install the system
  reboot: unmount the filesystems, export any ZFS pools and reboot the machine
* --disko-mode disko|mount|format
  set the disko mode to format, mount or destroy. Default is disko.
  disko: first unmount and destroy all filesystems on the disks we want to format, then run the create and mount mode
* --no-disko-deps
  This will only upload the disko script and not the partitioning tools dependencies.
  Installers usually have dependencies available.
  Use this option if your target machine has not enough RAM to store the dependencies in memory.
* --build-on auto|remote|local
  sets the build on settings to auto, remote or local. Default is auto.
  auto: tries to figure out, if the build is possible on the local host, if not falls back gracefully to remote build
  local: will build on the local host
  remote: will build on the remote host
USAGE
}

abort() {
  echo "aborted: $*" >&2
  exit 1
}

step() {
  echo "### $* ###"
}

parseArgs() {
  local substituteOnDestination=y
  local printBuildLogs=n
  local buildOnRemote=n
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -f | --flake)
      flake=$2
      shift
      ;;
    --target-host)
      sshConnection=$2
      shift
      ;;
    -i)
      sshPrivateKeyFile=$2
      shift
      ;;
    -p | --ssh-port)
      sshArgs+=("-p" "$2")
      shift
      ;;
    --ssh-option)
      sshArgs+=("-o" "$2")
      shift
      ;;
    -L | --print-build-logs)
      printBuildLogs=y
      ;;
    -s | --store-paths)
      diskoScript=$(readlink -f "$2")
      nixosSystem=$(readlink -f "$3")
      shift
      shift
      ;;
    --generate-hardware-config)
      if [[ $# -lt 3 ]]; then
        abort "Missing arguments for --generate-hardware-config <backend> <path>"
      fi
      case "$2" in
      nixos-facter | nixos-generate-config)
        hardwareConfigBackend=$2
        ;;
      *)
        abort "Unknown hardware config backend: $2"
        ;;
      esac
      hardwareConfigPath=$3
      shift
      shift
      ;;
    -t | --tty)
      echo "the '$1' flag is deprecated, a tty is now detected automatically" >&2
      ;;
    --help)
      showUsage
      exit 0
      ;;
    --kexec)
      kexecUrl=$2
      shift
      ;;
    --force-kexec)
      forceKexec=true
      shift
      ;;
    --kexec-extra-flags)
      kexecExtraFlags=$2
      shift
      ;;
    --kexec-upload-retries)
      kexecUploadRetries=$2
      shift
      ;;
    --kexec-upload-wait)
      kexecUploadWait=$2
      shift
      ;;
    --kexec-no-resume)
      kexecNoResume=y
      ;;
    --ssh-store-setting)
      key=$2
      value=$3
      sshStoreSettings+="&$key=$value"
      shift
      shift
      ;;
    --post-kexec-ssh-port)
      postKexecSshPort=$2
      shift
      ;;
    --copy-host-keys)
      copyHostKeys=y
      ;;
    --show-trace)
      nixBuildFlags+=("--show-trace")
      ;;
    --debug)
      enableDebug="-x"
      printBuildLogs=y
      set -x
      ;;
    --disko-mode)
      case "$2" in
      format | mount | disko)
        diskoMode=$2
        ;;
      *)
        abort "Supported values for --disko-mode are disko, mount and format. Unknown mode : $2"
        ;;
      esac

      shift
      ;;
    --no-disko-deps)
      diskoDeps=n
      ;;
    --build-on)
      case "$2" in
      auto | local | remote)
        buildOn=$2
        ;;
      *)
        abort "Supported values for --build-on are auto, local and remote. Unknown mode : $2"
        ;;
      esac

      shift
      ;;
    --extra-files)
      extraFiles=$2
      shift
      ;;
    --chown)
      extraFilesOwnership["$2"]="$3"
      shift
      shift
      ;;
    --disk-encryption-keys)
      diskEncryptionKeys["$2"]="$3"
      shift
      shift
      ;;
    --phases)
      phases[kexec]=0
      phases[disko]=0
      phases[install]=0
      phases[reboot]=0
      IFS=, read -r -a phaseList <<<"$2"
      for phase in "${phaseList[@]}"; do
        if [[ ${phases[$phase]:-unset} == unset ]]; then
          abort "Unknown phase: $phase"
        fi
        phases[$phase]=1
      done
      shift
      ;;
    --stop-after-disko)
      echo "WARNING: --stop-after-disko is deprecated, use --phases kexec,disko instead" 2>&1
      phases[kexec]=1
      phases[disko]=1
      phases[install]=0
      phases[reboot]=0
      ;;
    --no-reboot)
      echo "WARNING: --no-reboot is deprecated, use --phases kexec,disko,install instead" 2>&1
      phases[kexec]=1
      phases[disko]=1
      phases[install]=1
      phases[reboot]=0
      ;;
    --from)
      nixCopyOptions+=("--from" "$2")
      shift
      ;;
    --option)
      key=$2
      shift
      value=$2
      shift
      nixOptions+=("--option" "$key" "$value")
      ;;
    --no-substitute-on-destination)
      substituteOnDestination=n
      machineSubstituters=n
      ;;
    --no-use-machine-substituters)
      machineSubstituters=n
      ;;
    --build-on-remote)
      echo "WARNING: --build-on-remote is deprecated, use --build-on remote instead" 2>&1
      buildOnRemote=y
      buildOn="remote"
      ;;
    --env-password)
      envPassword=y
      ;;
    --vm-test)
      vmTest=y
      ;;
    *)
      if [[ -z ${sshConnection} ]]; then
        sshConnection="$1"
      else
        showUsage
        exit 1
      fi
      ;;
    esac
    shift
  done

  if [[ ${diskoMode} != "" ]]; then
    if [[ ${diskoScript} != "" ]]; then
      abort "--disko-mode cannot be used if --store-paths is used"
    fi
  else
    diskoMode=disko
  fi

  diskoAttr="${diskoMode}Script"

  if [[ ${diskoDeps} == "n" ]]; then
    diskoAttr="${diskoAttr}NoDeps"
  fi

  if [[ ${printBuildLogs} == "y" ]]; then
    nixOptions+=("-L")
  fi

  if [[ $substituteOnDestination == "y" ]]; then
    nixCopyOptions+=("--substitute-on-destination")
  fi

  if [[ $vmTest == "n" ]] && [[ -z ${sshConnection} ]]; then
    abort "ssh-host must be set"
  fi

  if [[ $buildOn == "local" ]] && [[ $buildOnRemote == "y" ]]; then
    abort "Conflicting flags: --build-on local and --build-on-remote used."
  fi

  if [[ -n ${flake} ]]; then
    if [[ $flake =~ ^(.*)\#([^\#\"]*)$ ]]; then
      flake="${BASH_REMATCH[1]}"
      flakeAttr="${BASH_REMATCH[2]}"
    fi
    if [[ -z ${flakeAttr} ]]; then
      echo "Please specify the name of the NixOS configuration to be installed, as a URI fragment in the flake-uri." >&2
      echo 'For example, to use the output nixosConfigurations.foo from the flake.nix, append "#foo" to the flake-uri.' >&2
      exit 1
    fi

    # Support .#foo shorthand
    if [[ $flakeAttr != nixosConfigurations.* ]]; then
      flakeAttr="nixosConfigurations.\"$flakeAttr\".config"
    fi
  fi

}

# ssh wrapper
runSshNoTty() {
  # shellcheck disable=SC2029
  # We want to expand "$@" to get the command to run over SSH
  ssh "${sshArgs[@]}" "$sshConnection" "$@"
}
runSshTimeout() {
  timeout 10 ssh "${sshArgs[@]}" "$sshConnection" "$@"
}
runSsh() {
  (
    set +x
    if [[ -n ${enableDebug} ]]; then
      echo -e "\033[1;34mSSH COMMAND:\033[0m ssh $sshTtyParam ${sshArgs[*]} $sshConnection $*\n"
    fi
    # shellcheck disable=SC2029
    # We want to expand "$@" to get the command to run over SSH
    ssh "$sshTtyParam" "${sshArgs[@]}" "$sshConnection" "$@"
  )
}

# Wait until the target accepts ssh again, or give up after `maxWait` seconds.
waitForSsh() {
  local maxWait=$1 waited=0
  while ! runSshTimeout -- true >/dev/null 2>&1; do
    if ((waited >= maxWait)); then
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# Probe the remote file size. Prints just a decimal byte count, or 0 if the
# file is missing / probe fails. Kept deliberately minimal: we only parse one
# number, so shell rc noise, motd banners, or missing tools can't poison the
# result. Hashing is expensive on multi-hundred-MB kexec tarballs and gives
# nothing that rsync's own block checksums don't already guarantee, so we
# skip it here.
remoteFileSize() {
  local remotePath=$1
  local quoted sz
  quoted=$(printf '%q' "$remotePath")
  # Wrap in `sh -c` with a sentinel so any stray login-shell output is
  # discarded; we grep the last all-digit line from the output.
  sz=$(runSshNoTty "
    if [ -f $quoted ]; then
      wc -c < $quoted 2>/dev/null | tr -d ' \t\n\r'
    else
      printf 0
    fi
    printf '\n'
  " 2>/dev/null | tr -cd '0-9\n' | awk 'NF{v=$0} END{print v+0}')
  [[ $sz =~ ^[0-9]+$ ]] || sz=0
  printf '%s' "$sz"
}

# Upload a local file to the target, resuming after interruptions and
# retrying on network failure.
#
# Strategy (kept intentionally simple):
#   1. Prefer rsync. When rsync exits 0 we TRUST it: rsync already verified
#      every block with a rolling+strong checksum, so we don't second-guess
#      it with a separate ssh stat. This removes a whole class of false
#      "verification failed" errors caused by noisy remote shells.
#   2. Fall back to streaming via ssh `cat` (with resume). In that case we
#      do a cheap size check only, because we streamed the bytes ourselves.
#
# Set NIXOS_ANYWHERE_UPLOAD_DEBUG=1 to see the raw commands and sizes.
#
# Usage: uploadFileResumable <local_path> <remote_path>
uploadFileResumable() {
  local localPath=$1 remotePath=$2
  local debug=${NIXOS_ANYWHERE_UPLOAD_DEBUG:-0}

  [[ -e $localPath ]] || abort "local file not found: $localPath"
  # Resolve symlinks so size checks and rsync all see the same bytes.
  if command -v readlink >/dev/null 2>&1; then
    localPath=$(readlink -f -- "$localPath" 2>/dev/null || echo "$localPath")
  fi
  [[ -f $localPath ]] || abort "not a regular file: $localPath"

  local localSize
  localSize=$(stat -c%s "$localPath" 2>/dev/null || stat -f%z "$localPath")
  [[ $localSize =~ ^[0-9]+$ ]] || abort "could not determine local size of $localPath"

  runSsh "mkdir -p $(printf '%q' "$(dirname "$remotePath")")"

  local useRsync=n
  if [[ $hasRsync == "y" && $(command -v rsync) && $kexecNoResume != "y" ]]; then
    useRsync=y
  fi

  local attempt=1 backoff=2
  while ((attempt <= kexecUploadRetries)); do
    step "Uploading $(basename "$localPath") (${localSize} bytes), attempt ${attempt}/${kexecUploadRetries}"

    local remoteSize
    remoteSize=$(remoteFileSize "$remotePath")
    ((debug)) && echo "DEBUG: remote size before upload = ${remoteSize}" >&2

    # Fast path: already the right size. Skip. rsync would also skip, but we
    # save a connection.
    if [[ $remoteSize == "$localSize" && $kexecNoResume != "y" ]]; then
      echo "remote file already at expected size (${localSize} bytes), skipping upload" >&2
      return 0
    fi

    # Anything larger than the source, or a forced fresh upload, gets wiped.
    if [[ $kexecNoResume == "y" ]] || ((remoteSize > localSize)); then
      ((debug)) && echo "DEBUG: wiping remote (noResume=$kexecNoResume, remoteSize=$remoteSize)" >&2
      runSsh "rm -f $(printf '%q' "$remotePath")"
      remoteSize=0
    fi

    local rc=0
    if [[ $useRsync == "y" ]]; then
      # rsync splits -e on whitespace and doesn't understand shell quoting,
      # so hand it a wrapper script that exec's ssh with our args verbatim.
      local rsyncSshWrapper="$tempDir/rsync-ssh"
      {
        echo "#!/usr/bin/env bash"
        # shellcheck disable=SC1003 # literal backslash is a shell line continuation
        echo 'exec ssh \'
        local a
        for a in "${sshArgs[@]}"; do
          echo "  $(printf '%q' "$a") \\"
        done
        echo '  "$@"'
      } >"$rsyncSshWrapper"
      chmod +x "$rsyncSshWrapper"
      # --append-verify resumes, but if the existing tail doesn't match it
      # aborts with exit 23. Only use it when there's something to resume.
      local rsyncResume=()
      if ((remoteSize > 0)); then
        rsyncResume=(--append-verify)
      fi
      rsync --copy-links --partial --inplace "${rsyncResume[@]}" --progress \
        -e "$rsyncSshWrapper" \
        "$localPath" "$sshConnection:$remotePath" || rc=$?
      if ((rc == 0)); then
        # rsync verified every block with its own checksums; trust it.
        ((debug)) && echo "DEBUG: rsync reported success, skipping extra verification" >&2
        return 0
      fi
      # rsync may have left a corrupt partial; wipe it and fall back to the
      # portable ssh-cat path on subsequent retries.
      echo "rsync failed (exit ${rc}); falling back to ssh streaming on retry" >&2
      runSsh "rm -f $(printf '%q' "$remotePath")" || true
      useRsync=n
    elif ((remoteSize > 0)); then
      echo "resuming from byte ${remoteSize}" >&2
      # tail -c +N is 1-indexed
      tail -c "+$((remoteSize + 1))" "$localPath" |
        runSsh "cat >> $(printf '%q' "$remotePath")" || rc=$?
    else
      runSsh "cat > $(printf '%q' "$remotePath")" <"$localPath" || rc=$?
    fi

    # Only reached on the ssh-streaming path (rsync success already returned).
    if ((rc == 0)); then
      local vSize
      vSize=$(remoteFileSize "$remotePath")
      ((debug)) && echo "DEBUG: remote size after upload = ${vSize} (expected ${localSize})" >&2
      if [[ $vSize == "$localSize" ]]; then
        return 0
      fi
      echo "size verification failed: remote=${vSize} expected=${localSize}; retrying" >&2
      runSsh "rm -f $(printf '%q' "$remotePath")"
    else
      echo "upload failed (exit ${rc}), waiting for ssh before retry" >&2
    fi

    attempt=$((attempt + 1))
    ((attempt <= kexecUploadRetries)) || break
    sleep "$backoff"
    backoff=$((backoff * 2))
    ((backoff > 60)) && backoff=60
    if ! waitForSsh "$kexecUploadWait"; then
      echo "timed out waiting ${kexecUploadWait}s for ssh" >&2
      return 1
    fi
  done

  return 1
}

nixCopy() {
  NIX_SSHOPTS="${sshArgs[*]}" nix copy \
    "${nixOptions[@]}" \
    "${nixCopyOptions[@]}" \
    "$@"
}
nixBuild() {
  NIX_SSHOPTS="${sshArgs[*]}" nix build \
    --print-out-paths \
    --no-link \
    "${nixBuildFlags[@]}" \
    "${nixOptions[@]}" \
    "$@"
}

runVmTest() {
  if [[ -z ${flakeAttr} ]]; then
    echo "--vm-test is not supported with --store-paths" >&2
    echo "Please use --flake instead or build config.system.build.installTest of your nixos configuration manually" >&2
    exit 1
  fi

  if [[ ${buildOn} == "remote" ]]; then
    echo "--vm-test is not supported with --build-on-remote" >&2
    exit 1
  fi
  if [[ -n ${extraFiles} ]]; then
    echo "--vm-test is not supported with --extra-files" >&2
    exit 1
  fi
  if [ ${#diskEncryptionKeys[@]} -gt 0 ]; then
    echo "--vm-test is not supported with --disk-encryption-keys" >&2
    exit 1
  fi
  nix build \
    --print-out-paths \
    --no-link \
    -L \
    "${nixBuildFlags[@]}" \
    "${nixOptions[@]}" \
    "${flake}#${flakeAttr}.system.build.installTest"
}

uploadSshKey() {
  # ssh-copy-id requires this directory
  local sshCopyHome="$HOME"
  if ! mkdir -p "$HOME/.ssh/" 2>/dev/null; then
    # Fallback: create a temporary home directory for ssh-copy-id in tempDir
    sshCopyHome="$tempDir/ssh-home"
    mkdir -p "$sshCopyHome/.ssh"
    echo "Warning: Could not create $HOME/.ssh, using temporary directory: $sshCopyHome"
  fi

  if [[ -n ${sshPrivateKeyFile} ]]; then
    cp "$sshPrivateKeyFile" "$tempDir/nixos-anywhere"
    ssh-keygen -y -f "$tempDir/nixos-anywhere" >"$tempDir/nixos-anywhere.pub"
  else
    # we generate a temporary ssh keypair that we can use during nixos-anywhere
    ssh-keygen -t ed25519 -f "$tempDir"/nixos-anywhere -P "" -C "nixos-anywhere" >/dev/null
  fi

  step Uploading install SSH keys
  until
    if [[ ${envPassword} == y ]]; then
      HOME="$sshCopyHome" sshpass -e \
        ssh-copy-id \
        -o ConnectTimeout=10 \
        "${sshArgs[@]}" \
        "$sshConnection"
    else
      # To override `IdentitiesOnly=yes` set in `sshArgs` we need to set
      # `IdentitiesOnly=no` first as the first time an SSH option is
      # specified on the command line takes precedence
      HOME="$sshCopyHome" ssh-copy-id \
        -o IdentitiesOnly=no \
        -o ConnectTimeout=10 \
        "${sshArgs[@]}" \
        "$sshConnection"
    fi
  do
    sleep 3
  done
}

importFacts() {
  step Gathering machine facts
  local facts filteredFacts
  if ! facts=$(runSsh -o ConnectTimeout=10 enableDebug=$enableDebug sh -- <"$here"/get-facts.sh); then
    exit 1
  fi
  filteredFacts=$(echo "$facts" | grep -E '^(has|is|remote)[A-Za-z0-9_]+=\S+')
  if [[ -z $filteredFacts ]]; then
    abort "Retrieving host facts via SSH failed. Check with --debug for the root cause, unless you have done so already"
  fi

  # disable debug output temporarily to prevent log spam
  set +x

  # make facts available in script
  # shellcheck disable=SC2046
  export $(echo "$filteredFacts" | xargs)

  # Necessary to prevent Bash erroring before printing out which fact had an issue
  set +u
  for var in isOs isArch isInstaller isContainer isRoot hasIpv6Only hasTar hasCpio hasSudo hasDoas hasWget hasCurl hasSetsid; do
    if [[ -z ${!var} ]]; then
      abort "Failed to retrieve fact $var from host"
    fi
  done
  set -u

  if [[ -n ${enableDebug} ]]; then
    set -x
  fi

  if [[ ${isRoot} == "y" ]]; then
    maybeSudo=
  elif [[ ${hasSudo} == "y" ]]; then
    maybeSudo=sudo
  elif [[ ${hasDoas} == "y" ]]; then
    maybeSudo=doas
  else
    # shellcheck disable=SC2016
    abort 'Unable to find a command to use to escalate privileges: Could not find `sudo` or `doas`'
  fi
}

checkBuildLocally() {
  local system extraPlatforms machineSystem
  system="$(nix --extra-experimental-features 'nix-command flakes' config show system)"
  extraPlatforms="$(nix --extra-experimental-features 'nix-command flakes' config show extra-platforms)"

  if [[ $# -gt 0 ]]; then
    machineSystem=$1
  elif [[ -n ${nixosSystem} ]]; then
    machineSystem="$(cat "${nixosSystem}"/system)"
  else
    machineSystem="$(nix --extra-experimental-features 'nix-command flakes' eval --raw "${flake}"#"${flakeAttr}".pkgs.system 2>/dev/null || echo "unknown")"
    if [[ ${machineSystem} == "unknown" ]]; then
      buildOn=auto
      return
    fi
  fi

  if [[ ${system} == "${machineSystem}" ]]; then
    buildOn=local
    return
  fi

  if [[ ${extraPlatforms} == "*${machineSystem}*" ]]; then
    buildOn=local
    return
  fi

  local entropy
  entropy="$(date +'%Y%m%d%H%M%S')"

  if nix build \
    -L \
    "${nixOptions[@]}" \
    --expr \
    "derivation { system = \"$machineSystem\"; name = \"env-$entropy\"; builder = \"/bin/sh\"; args = [ \"-c\" \"echo > \$out\" ]; }"; then
    # The local build failed
    buildOn=local
    return
  fi

  buildOn=remote
}

generateHardwareConfig() {
  mkdir -p "$(dirname "$hardwareConfigPath")"
  case "$hardwareConfigBackend" in
  nixos-facter)
    if [[ ${hasNixOSFacter} == "n" ]]; then
      step "Generating facter.json using nixos-facter from nixpkgs"

      # We need to quote all the flags before they get passed to SSH
      # otherwise SSH will drop the quotes which is necessary for
      # `--extra-experimental-features "nix-command flakes"`.
      # We can use the following Bash-ism described at: https://www.gnu.org/savannah-checkouts/gnu/bash/manual/bash.html#Shell-Parameter-Expansion-1
      # For more information: https://unix.stackexchange.com/questions/379181/escape-a-variable-for-use-as-content-of-another-script
      runSshNoTty -o ConnectTimeout=10 \
        nix shell "${nixOptions[@]@Q}" nixpkgs#nixos-facter -c ${maybeSudo} nixos-facter >"$hardwareConfigPath"
    else
      step "Generating facter.json using nixos-facter"
      runSshNoTty -o ConnectTimeout=10 ${maybeSudo} nixos-facter >"$hardwareConfigPath"
    fi
    ;;
  nixos-generate-config)
    step "Generating hardware-configuration.nix using nixos-generate-config"
    runSshNoTty -o ConnectTimeout=10 nixos-generate-config --show-hardware-config --no-filesystems >"$hardwareConfigPath"
    ;;
  *)
    abort "Unknown hardware config backend: $hardwareConfigBackend"
    ;;
  esac

  # to make sure nix knows about the new file
  if command -v git >/dev/null; then
    # handle relative paths
    hardwareConfigPath="$(realpath "$hardwareConfigPath")"
    pushd "$(dirname "$hardwareConfigPath")"
    if git rev-parse --is-inside-work-tree >/dev/null; then
      git add --intent-to-add --force -- "$hardwareConfigPath"
    fi
    popd
  fi
}

runKexec() {
  if [[ ${isInstaller} == "y" ]] && [[ ${forceKexec} != "true" ]]; then
    return
  fi

  if [[ ${isContainer} != "none" ]]; then
    echo "WARNING: This script does not support running from a '${isContainer}' container. kexec will likely not work" >&2
  fi

  if [[ $kexecUrl == "" ]]; then
    case "${isArch}" in
    x86_64 | aarch64)
      kexecUrl="https://github.com/nix-community/nixos-images/releases/download/nixos-26.11/nixos-kexec-installer-noninteractive-${isArch}-linux.tar.gz"
      ;;
    *)
      abort "Unsupported architecture: ${isArch}. Our default kexec images only support x86_64 and aarch64 CPUs. Check out https://nix-community.github.io/nixos-anywhere/howtos/custom-kexec.html for more information."
      ;;
    esac
  fi

  step Switching system into kexec

  # no way to reach global ipv4 destinations, use gh-v6.com automatically if github url
  if [[ ${hasIpv6Only} == "y" ]] && [[ $kexecUrl == "https://github.com/"* ]]; then
    kexecUrl=${kexecUrl/"github.com"/"gh-v6.com"}
  fi

  # Handle kexec operation failures
  handleKexecFailure() {
    local operation=$1

    # Try to fetch the log file
    local logContent=""
    if logContent=$(
      set +x
      # shellcheck disable=SC2016 # We want $HOME to expand on the remote server
      runSsh 'cat "$HOME/kexec/nixos-anywhere.log" 2>/dev/null' 2>/dev/null
    ); then
      echo "Remote output log:" >&2
      echo "$logContent" >&2
    fi
    echo "$operation failed" >&2
    exit 1
  }

  # Define common remote commands template
  local remoteCommandTemplate
  remoteCommandTemplate="
# Run kexec commands with sudo if needed
{
  set -eu ${enableDebug}
  cd \"\$HOME/kexec\"
  echo Downloading kexec tarball, this may take a moment...
  # Execute tar command
  %TAR_COMMAND%
  TMPDIR=\"\$HOME/kexec\" ${maybeSudo} setsid --wait \"\$HOME/kexec/kexec/run\" --kexec-extra-flags $(printf '%q' "$kexecExtraFlags")
} 2>&1 | tee \"\$HOME/kexec/nixos-anywhere.log\" || true

# The script will likely disconnect us, so we consider it successful if we see the kexec message
if ! grep -q 'machine will boot into nixos' \"\$HOME/kexec/nixos-anywhere.log\"; then
  echo 'Kexec may have failed - check output above'
  exit 1
fi
"

  # Define upload commands
  local localUploadCommand=()
  local remoteUploadCommand=()

  # gnu tar cannot automatically detect the compression when decompressing via stdin
  tarDecomp=""
  if [[ ${kexecUrl} =~ \.tar\.gz$ ]]; then
    tarDecomp="--gzip"
  elif [[ ${kexecUrl} =~ \.tar\.xz$ ]]; then
    tarDecomp="--xz"
  elif [[ ${kexecUrl} =~ \.tar\.zst$ ]]; then
    tarDecomp="--zstd"
  elif [[ ${kexecUrl} =~ \.tar$ ]]; then
    tarDecomp=""
  fi

  # Keep the original extension on the remote so the extraction flag stays
  # consistent with what we detected above.
  local remoteTarballName="kexec-tarball.tar.gz"
  if [[ ${kexecUrl} =~ \.tar\.xz$ ]]; then
    remoteTarballName="kexec-tarball.tar.xz"
  elif [[ ${kexecUrl} =~ \.tar\.zst$ ]]; then
    remoteTarballName="kexec-tarball.tar.zst"
  elif [[ ${kexecUrl} =~ \.tar$ ]]; then
    remoteTarballName="kexec-tarball.tar"
  fi
  local remoteTarballPath="\$HOME/kexec/${remoteTarballName}"

  local useResumableUpload=n
  if [[ -f $kexecUrl ]]; then
    useResumableUpload=y
  elif [[ $hasWget == "y" ]]; then
    remoteUploadCommand=(wget "$kexecUrl" -O-)
  elif [[ $hasCurl == "y" ]]; then
    remoteUploadCommand=(curl --fail -Ss -L "$kexecUrl")
  else
    # Fallback to local curl
    localUploadCommand=(curl --fail -Ss -L "${kexecUrl}")
  fi

  local tarCommand
  if [[ $useResumableUpload == "y" || ${#localUploadCommand[@]} -gt 0 ]]; then
    tarCommand="cat \"${remoteTarballPath}\" | tar -xv ${tarDecomp}"
  else
    tarCommand="$(printf '%q ' "${remoteUploadCommand[@]}") | tar -xv ${tarDecomp}"
  fi

  local remoteCommands
  remoteCommands=${remoteCommandTemplate//'%TAR_COMMAND%'/$tarCommand}

  # Create and execute the script on the remote system
  # shellcheck disable=SC2016 # We want $HOME to expand on the remote server
  runSsh 'mkdir -p "$HOME/kexec" && cat > "$HOME/kexec/nixos-anywhere-kexec.sh"' <<EOF
$remoteCommands
EOF
  if [[ $useResumableUpload == "y" ]]; then
    # Resolve $HOME once; uploadFileResumable needs a concrete path since it
    # runs several ssh commands against the same file.
    local remoteHome
    # shellcheck disable=SC2016 # We want $HOME to expand on the remote server
    remoteHome=$(runSshNoTty 'printf %s "$HOME"')
    # shellcheck disable=SC2016 # literal $HOME intended in the message
    [[ -n $remoteHome ]] || abort 'could not determine remote $HOME'
    uploadFileResumable "$kexecUrl" "${remoteHome}/kexec/${remoteTarballName}" ||
      handleKexecFailure "Kexec tarball upload"
  elif [[ ${#localUploadCommand[@]} -gt 0 ]]; then
    # shellcheck disable=SC2016 # We want $HOME to expand on the remote server
    "${localUploadCommand[@]}" | runSsh "cat > \"\$HOME/kexec/${remoteTarballName}\""
  fi
  # shellcheck disable=SC2016 # We want $HOME to expand on the remote server
  runSsh 'bash "$HOME/kexec/nixos-anywhere-kexec.sh"' || handleKexecFailure "Kexec"

  # use the default SSH port to connect at this point
  local i
  for i in "${!sshArgs[@]}"; do
    if [[ ${sshArgs[i]} == "-p" ]]; then
      sshArgs[i + 1]=$postKexecSshPort
      break
    fi
  done

  # wait for machine to become unreachable.
  while runSshTimeout -- exit 0; do sleep 1; done

  # After kexec we explicitly set the user to root@
  sshConnection="root@${sshHost}"

  # waiting for machine to become available again
  until runSsh -o ConnectTimeout=10 -- exit 0; do sleep 5; done

  importFacts

  if [[ ${isInstaller} == "n" ]]; then
    abort "Failed to kexec into NixOS installer"
  fi
}

runDisko() {
  local diskoScript=$1
  for path in "${!diskEncryptionKeys[@]}"; do
    step "Uploading ${diskEncryptionKeys[$path]} to $path"
    runSsh "umask 077; mkdir -p \"$(dirname "$path")\"; cat > $path" <"${diskEncryptionKeys[$path]}"
  done
  if [[ -n ${diskoScript} ]]; then
    nixCopy --no-check-sigs --to "ssh-ng://$sshConnection?$sshStoreSettings" "$diskoScript"
  elif [[ ${buildOn} == "remote" ]]; then
    step Building disko script
    diskoScript=$(
      nixBuild "${flake}#${flakeAttr}.system.build.${diskoAttr}" \
        --eval-store auto --store "ssh-ng://$sshConnection?ssh-key=$tempDir%2Fnixos-anywhere&$sshStoreSettings"
    )
  fi

  step Formatting hard drive with disko
  runSsh "$diskoScript"
}

nixosInstall() {
  local nixosSystem=$1
  if [[ -n ${nixosSystem} ]]; then
    step Uploading the system closure
    nixCopy --no-check-sigs --to "ssh-ng://$sshConnection?remote-store=local%3Froot=%2Fmnt&$sshStoreSettings" "$nixosSystem"
  elif [[ ${buildOn} == "remote" ]]; then
    step Building the system closure
    nixosSystem=$(
      nixBuild "${flake}#${flakeAttr}.system.build.toplevel" \
        --eval-store auto --store "ssh-ng://$sshConnection?ssh-key=$tempDir%2Fnixos-anywhere&remote-store=local%3Froot=%2Fmnt&$sshStoreSettings"
    )
  fi

  if [[ -n ${extraFiles} ]]; then
    step Copying extra files
    tar -C "$extraFiles" -cpf- . | runSsh "tar -C /mnt -xf- --no-same-owner"

    runSsh "chmod 755 /mnt" # tar also changes permissions of /mnt
  fi

  if [[ ${#extraFilesOwnership[@]} -gt 0 ]]; then
    # shellcheck disable=SC2016
    printf "%s\n" "${!extraFilesOwnership[@]}" "${extraFilesOwnership[@]}" | pr -2t | runSsh 'while read file ownership; do chown -R "$ownership" "/mnt/$file"; done'
  fi

  step Installing NixOS
  runSsh sh <<SSH
set -eu ${enableDebug}
# when running not in nixos we might miss this directory, but it's needed in the nixos chroot during installation
export PATH="\$PATH:/run/current-system/sw/bin"

if [ ! -d "/mnt/tmp" ]; then
  # needed for installation if initrd-secrets are used
  mkdir -p /mnt/tmp
  chmod 777 /mnt/tmp
fi

if [ ${copyHostKeys-n} = "y" ]; then
  # NB we copy host keys that are in turn copied by kexec installer.
  mkdir -m 755 -p /mnt/etc/ssh
  for p in /etc/ssh/ssh_host_*; do
    # Skip if the source file does not exist (i.e. glob did not match any files)
    # or the destination already exists (e.g. copied with --extra-files).
    if [ ! -e "\$p" ] || [ -e "/mnt/\$p" ]; then
      continue
    fi
    cp -a "\$p" "/mnt/\$p"
  done
fi
# https://stackoverflow.com/a/13864829
if [ ! -z ${NIXOS_NO_CHECK+0} ]; then
  export NIXOS_NO_CHECK
fi
nixos-install --no-root-passwd --no-channel-copy --system "$nixosSystem"
SSH

}

nixosReboot() {
  step Rebooting
  runSsh sh <<SSH
  if command -v zpool >/dev/null && [ "\$(zpool list)" != "no pools available" ]; then
    # we always want to export the zfs pools so people can boot from it without force import
    umount -Rv /mnt/
    swapoff -a
    zpool export -a || true
  fi
  nohup sh -c 'sleep 6 && reboot' >/dev/null 2>&1 &
SSH

  step Waiting for the machine to become unreachable due to reboot
  while runSshTimeout -- exit 0; do sleep 1; done
}

main() {
  parseArgs "$@"

  if [[ ${vmTest} == y ]]; then
    if [[ ${hardwareConfigBackend} != "none" ]]; then
      abort "--vm-test is not supported with --generate-hardware-config. You need to generate the hardware configuration before you can run the VM test." >&2
    fi
    runVmTest
    exit 0
  fi

  if [[ ${buildOn} == "auto" ]]; then
    checkBuildLocally
  fi

  # parse flake nixos-install style syntax, get the system attr
  if [[ -n ${flake} ]]; then
    if [[ ${buildOn} == "local" ]] && [[ ${hardwareConfigBackend} == "none" ]]; then
      if [[ ${phases[disko]} == 1 ]]; then
        diskoScript=$(nixBuild "${flake}#${flakeAttr}.system.build.${diskoAttr}")
      fi
      if [[ ${phases[install]} == 1 ]]; then
        nixosSystem=$(nixBuild "${flake}#${flakeAttr}.system.build.toplevel")
      fi
    fi
  elif [[ -n ${diskoScript} ]] && [[ -n ${nixosSystem} ]]; then
    if [[ ! -e ${diskoScript} ]] || [[ ! -e ${nixosSystem} ]]; then
      abort "${diskoScript} and ${nixosSystem} must be existing store-paths"
    fi
  else
    abort "--flake or --store-paths must be set"
  fi

  if [[ -n ${SSH_PRIVATE_KEY} ]] && [[ -z ${sshPrivateKeyFile} ]]; then
    # $tempDir is getting deleted on trap EXIT
    sshPrivateKeyFile="$tempDir/from-env"
    (
      umask 077
      printf '%s\n' "$SSH_PRIVATE_KEY" >"$sshPrivateKeyFile"
    )
  fi

  sshSettings=$(ssh "${sshArgs[@]}" -G "${sshConnection}")
  sshUser=$(echo "$sshSettings" | awk '/^user / { print $2 }')
  sshHost="${sshConnection//*@/}"

  # If kexec phase is not present, we assume kexec has already been run
  # and change the user to root@<sshHost> for the rest of the script.
  if [[ ${phases[kexec]} != 1 ]]; then
    sshConnection="root@${sshHost}"
  fi

  uploadSshKey

  importFacts

  if [[ ${hasTar-n} == "n" ]]; then
    abort "no tar command found, but required to unpack kexec tarball"
  fi

  if [[ ${hasCpio-n} == "n" ]]; then
    abort "no cpio command found, but required to build the new initrd"
  fi

  if [[ ${hasSetsid-n} == "n" ]]; then
    abort "no setsid command respecting --wait found, but required to run the kexec script under a new session"
  fi

  if [[ ${isOs} != "Linux" ]]; then
    abort "This script requires Linux as the operating system, but got $isOs"
  fi

  if [[ ${phases[kexec]} == 1 ]]; then
    runKexec
  fi

  if [[ ${hardwareConfigBackend} != "none" ]]; then
    generateHardwareConfig
  fi

  # Before we do not have a valid hardware configuration we don't know the machine system
  if [[ ${buildOn} == "auto" ]]; then
    local remoteSystem
    remoteSystem=$(runSshNoTty -o ConnectTimeout=10 nix --extra-experimental-features nix-command config show system)
    checkBuildLocally "${remoteSystem}"
    # if we cannot figure it out at this point, we will build on the remote host
    if [[ ${buildOn} == "auto" ]]; then
      buildOn=remote
    fi
  fi

  if [[ ${buildOn} != "remote" ]] && [[ -n ${flake} ]] && [[ -z ${diskoScript} ]]; then
    if [[ ${phases[disko]} == 1 ]]; then
      diskoScript=$(nixBuild "${flake}#${flakeAttr}.system.build.${diskoAttr}")
    fi
    if [[ ${phases[install]} == 1 ]]; then
      nixosSystem=$(nixBuild "${flake}#${flakeAttr}.system.build.toplevel")
    fi
  fi

  # Installation will fail if non-root user is used for installer.
  # Switch to root user by copying authorized_keys.
  if [[ ${isInstaller} == "y" ]] && [[ ${sshUser} != "root" ]]; then
    # Allow copy to fail if authorized_keys does not exist, like if using /etc/ssh/authorized_keys.d/
    runSsh "${maybeSudo} mkdir -p /root/.ssh; ${maybeSudo} cp ~/.ssh/authorized_keys /root/.ssh || true"
    sshConnection="root@${sshHost}"
  fi

  # Get substituters from the machine and add them to the installer
  if [[ ${machineSubstituters} == "y" && -n ${flake} ]]; then
    substituters=$(nix eval "${nixOptions[@]}" --apply toString "${flake}"#"${flakeAttr}".nix.settings.substituters)
    trustedPublicKeys=$(nix eval "${nixOptions[@]}" --apply toString "${flake}"#"${flakeAttr}".nix.settings.trusted-public-keys)

    runSsh sh <<SSH || true
mkdir -p ~/.config/nix
echo "extra-substituters = ${substituters}" >> ~/.config/nix/nix.conf
echo "extra-trusted-public-keys = ${trustedPublicKeys}" >> ~/.config/nix/nix.conf
SSH
  fi

  if [[ ${phases[disko]} == 1 ]]; then
    runDisko "$diskoScript"
  fi

  if [[ ${phases[install]} == 1 ]]; then
    nixosInstall "$nixosSystem"
  fi

  if [[ ${phases[reboot]} == 1 ]]; then
    nixosReboot
  fi

  step "Done!"
}

main "$@"
