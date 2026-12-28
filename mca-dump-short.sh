#!/usr/bin/env bash
#shellcheck disable=SC2329

# Do not add 'set -e': errors are handled explicitly by checking $? so that we can return a JSON error
set -uo pipefail

declare HE_RSA_SSH_KEY_OPTIONS='-o PubkeyAcceptedKeyTypes=+ssh-rsa -o HostKeyAlgorithms=+ssh-rsa'

#AP|SWITCH|SWITCH_FEATURE_DISCOVERY|SWITCH_DISCOVERY|UDMP|USG
declare -A VALIDATOR_BY_TYPE
VALIDATOR_BY_TYPE["AP"]=".vap_table? != null and .radio_table != null"
VALIDATOR_BY_TYPE["UDMP"]=".network_table? != null"
VALIDATOR_BY_TYPE["USG-LITE"]=".network_table? != null"
VALIDATOR_BY_TYPE["USG"]="( .network_table? != null ) and ( .network_table | map(select(.mac!=null)) | length>0 )"
declare -A OPTIONAL_VALIDATOR_BY_TYPE
declare -A OPTION_MESSAGE
#OPTIONAL_VALIDATOR_BY_TYPE["USG"]=" ( ( .[\"system-stats\"].temps | length ) == 4 ) "
#OPTION_MESSAGE["USG"]="missingTemperatures"

declare RETRIABLE_ERROR=250
declare SSH_CONNECT_TIMEOUT=5

#---------------------------------------------------------------------------------------
# Utilities

function runWithTimeout () { 
	local timeout=$1
	shift
	"$@" &
	local child=$!
	# Avoid default notification in non-interactive shell for SIGTERM
	trap -- "" SIGTERM
	local now; now=$(date +%s%N); now="${now:0:-6}"
	local endDate; endDate=$(( now + timeout*1000 ))
	local running=true
	( 	while (( now < endDate )) && [[ -n "${running}" ]];  
	  	do 
	  		sleep 0.1
			if ! ps -p ${child} > /dev/null; then
				running=
			fi
			now=$(date +%s%N); now="${now:0:-6}"
		done
		if [[ -n "${running}" ]]; then kill ${child} 2> /dev/null; fi
	) &
	wait ${child}
}


# usage: jsonWithReason <errorKey> <reason>
# The reason is the value of errorKey, as this is what the "Check for error in JSON" preprocessing of Zabbix shows
function jsonWithReason() {
	local key=$1
	# Quotes and backslashes are dropped and control characters become spaces, so that the JSON is always valid
	local reason; reason=$(printf '%s' "$2" | tr -d "\"'\\\\" | tr '[:cntrl:]' ' ')
	if [[ -z "${reason// /}" ]]; then reason="unknown error"; fi	# an empty value is not an error for Zabbix
	local t; t=$(date +"%T")
	echo '{ "at":"'"${t}"'", "r":"'"${reason}"'", "device":"'"${TARGET_DEVICE:-}"'", "'"${key}"'":"'"${reason}"'" }'
}

function errorJsonWithReason() 				{ jsonWithReason mcaDumpError "$1"; }
function validationErrorJsonWithReason() 	{ jsonWithReason mcaDumpValidationError "$1"; }
function timeoutJsonWithReason() 			{ jsonWithReason mcaDumpTimeout "$1"; }

# 124: timed out, 137: timed out and had to be killed
function isTimeoutCode() { (( $1 == 124 || $1 == 137 )); }

# Seconds left before TIMEOUT expires. SECONDS is reset right before we start talking to the device
function remainingTime() {
	local remaining=$(( TIMEOUT - SECONDS ))
	echo $(( remaining > 1 ? remaining : 1 ))	# never 0, which means no limit to timeout
}

function insertWarningIntoJsonOutput() {
	local warning=$1
	local output=$2
	echo "${output}" | jq ". + { mcaDumpWarning: { \"${warning}\": true } }"
	echoErr "warning: $warning"
}

declare MAX_LOGGED_ERROR=2000 # characters. Errors may include the full mca-dump output
function echoErr() {
	local error=$1
	if [[ -z "${VERBOSE:-}" ]] && (( ${#error} > MAX_LOGGED_ERROR )); then
		error="${error:0:MAX_LOGGED_ERROR}... ($(( ${#error} - MAX_LOGGED_ERROR )) more characters, use -v to log them all)"
	fi
	{
		echo "----------------------------------"
		echo "$(date) $TARGET_DEVICE"
		echo "Command: ${FULL_ARGS}"
		echo
		echo "  ${error}"
	} 2>/dev/null >> "${errFile}"
	if [[ -f "/./.dockerenv" ]]; then   # also echo the error to docker logs if running inside a container
		echo "  ${error}" 2>/dev/null >> /proc/1/fd/1
	fi
	# Zabbix appends stderr to the item value, which would corrupt the JSON
	if [[ -n "${VERBOSE:-}" ]]; then echo "$error" >&2; fi
}

function issueSSHCommand() {
	local command=$*
 	if [[ -n "${VERBOSE:-}" ]]; then
 		#shellcheck disable=SC2086
 		echo ${SSHPASS_OPTIONS} ssh ${SSH_PORT} ${VERBOSE_SSH} ${HE_RSA_SSH_KEY_OPTIONS} ${BATCH_MODE} -o LogLevel=Error -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o StrictHostKeyChecking=accept-new ${PRIVKEY_OPTION} "${USER}@${TARGET_DEVICE}" "$command" >&2
 	fi
 	#shellcheck disable=SC2086
	timeout --signal=HUP --kill-after=5 "$(remainingTime)" ${SSHPASS_OPTIONS} ssh ${SSH_PORT} ${VERBOSE_SSH} ${HE_RSA_SSH_KEY_OPTIONS} ${BATCH_MODE} -o LogLevel=Error -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o StrictHostKeyChecking=accept-new ${PRIVKEY_OPTION} "${USER}@${TARGET_DEVICE}" "$command"
}

declare TRUNCATE_ABOVE=1000000 # 1M
declare TRUNCATE_TO=500000 # well below TRUNCATE_ABOVE, so that we don't truncate at each invocation
# Never writes to stderr, see echoErr
function truncateFile() {
	local file=$1
	if ! [[ -f "$file" ]]; then return; fi
	local size
	if ! size=$(wc -c 2>/dev/null < "$file"); then return; fi
	if (( size > TRUNCATE_ABOVE )); then
		# TMP_DIR is specific to this process: several instances may be truncating at the same time
		local tmpFile="${TMP_DIR}/truncated"
		if tail -c "$TRUNCATE_TO" "$file" > "$tmpFile" 2>/dev/null; then
			chmod 600 "$tmpFile" 2>/dev/null
			mv -f "$tmpFile" "$file" 2>/dev/null
		fi
	fi
}

function truncateLogs() {
	truncateFile "$errFile"
	truncateFile "$logFile"
}

# Only their owner may read the logs
function makeLogsPrivate() {
	if ! [[ -e "$errFile" ]]; then ( umask 077; : >> "$errFile" ) 2>/dev/null; fi
	if [[ -n "${ECHO_OUTPUT:-}" && ! -e "$logFile" ]]; then ( umask 077; : >> "$logFile" ) 2>/dev/null; fi
	local file
	for file in "$errFile" "$logFile"; do
		if [[ -f "$file" && -O "$file" ]]; then chmod 600 "$file" 2>/dev/null; fi
	done
}

# Also runs when we are killed by a SIGTERM, for example when Zabbix times out
function cleanup() {
	truncateLogs
	rm -rf "${TMP_DIR}"
}

#---------------------------------------------------------------------------------------
# Fan Discovery

function fanDiscovery() {
	local -n exitCode=$1; exitCode=0
	local -n output=$2; output=
	local errorFile; errorFile=$(mktemp "${TMP_DIR}/ssh-XXXXXX")
	local sensors; sensors=$(issueSSHCommand sensors 2> "${errorFile}")
	exitCode=$?
	local sshErrors; sshErrors=$(cat "${errorFile}")
	rm -f "${errorFile}"
	if [[ -n "${VERBOSE}${VERBOSE_SSH}" && -n "${sshErrors}" ]]; then echoErr "${sshErrors}"; fi

	if isTimeoutCode "$exitCode"; then
		output=$(timeoutJsonWithReason "timeout ($exitCode)")
	elif (( exitCode )); then
		output=$(errorJsonWithReason "Remote pb: ${sshErrors} ${sensors}")
	else
		# having no fans is not an error: return an empty list
		local fan
		local separator=
		output="[ "
		for fan in $(echo "${sensors}" | grep -E "^fan[0-9]:" | cut -d: -f1); do
			output+="${separator}{ \"name\": \"${fan}\" }"
			separator=","
		done
		output+=" ]"
	fi
}

#---------------------------------------------------------------------------------------
# Switch Discovery


# thanks @zpolisensky for this contribution
#shellcheck disable=SC2016
PORT_NAMES_AWK='
BEGIN { first=1; countedPortId=0; portId="" }
# not a port unless one of the next 2 rules matches: ignore the descriptions of vlans, lags..
/^interface / { portId="" }
# (UBNT) dialect: interface 0/1
match($0, "^interface 0/[0-9]+$") {
	portId=substr($2,3)
}
# USW-Flex-XG dialect: interface GigabitEthernet1, interface TenGigabitEthernet1.. numbered in order of appearance
match($0, "^interface [A-Za-z0-9]+$") && tolower($2) !~ /^(vlan|lag)/ {
	countedPortId=countedPortId+1
	portId=countedPortId
}
# may be indented, and in single quotes (\047), double quotes or no quotes
/^[ \t]*description / && portId != "" {
		desc=$0
		sub(/^[ \t]*description +/, "", desc)
		sub(/[ \t]+$/, "", desc)
		gsub(/[ \t]+/, " ", desc)
		if (desc ~ /^\047.*\047$/ || desc ~ /^".*"$/) desc=substr(desc, 2, length(desc)-2)
		defaultDesc="Port " portId
		if (first != 1) printf "| "
		first=0
		if ( desc == defaultDesc) 
			desc="-"
		else
			desc="(" desc ")"
		# escape backslashes and double quotes for jq
		gsub(/\\/, "&&", desc)
		gsub(/"/, "\\\\&", desc)
		printf "%s", ".port_table[" portId-1 "] += { \"port_desc\": \"" desc "\" }"
	}'





declare SWITCH_DISCOVERY_DIR="/tmp/unifiSwitchDiscovery"
declare SWITCH_DISCOVERY_TIMEOUT=60
declare EXPECT_TIMEOUT=$(( SWITCH_DISCOVERY_TIMEOUT - 5 )) # expect must stop first, or it could recreate its log after we remove it
function startSwitchDiscovery() {
	local err=0
	local jqProgram=$1
	local exp; exp=$(command -v expect)
	if [[ -z "${exp}" ]]; then exp=$(ls /usr/bin/expect 2>/dev/null); fi
	if [[ -z "${exp}" ]]; then 
		OUTPUT=$(errorJsonWithReason "please install 'expect' to run SWITCH_DISCOVERY")
		return 1
	else
		mkdir -p "${SWITCH_DISCOVERY_DIR}"
		# leftovers of -w, or of instances that could not clean up
		find "${SWITCH_DISCOVERY_DIR}" -type f -name 'switchPorts-*.jq-*' -mmin +1440 -delete 2>/dev/null
		#shellcheck disable=SC2034 
		# o=$(runWithTimeout 60 retrievePortNamesInto "${jqProgram}") &
		#	nohup needs a cmd-line utility
		#	nohup runWithTimeout 60 retrievePortNamesInto "${jqProgram}" &
		#(set -m; runWithTimeout 60 retrievePortNamesInto "${jqProgram}" &) &
		#runWithTimeout 60 retrievePortNamesInto "${jqProgram}" &
		if [[ -n "${VERBOSE_PORT_DISCOVERY:-}" ]]; then
			runWithTimeout "${SWITCH_DISCOVERY_TIMEOUT}" retrievePortNamesInto "${jqProgram}" || err=$?
		else
			# stderr must be redirected as well, otherwise Zabbix waits for this background job to complete
			runWithTimeout "${SWITCH_DISCOVERY_TIMEOUT}" retrievePortNamesInto "${jqProgram}" > /dev/null 2>&1 < /dev/null & disown
		fi
	fi
	return $err
}

# Must run in its own subshell, see the EXIT trap
#shellcheck disable=SC2329
function retrievePortNamesInto() {
	local err=0
	local jqFile=$1
	local logFile="$1-$RANDOM.log"
	local tmpFile="$1-$RANDOM.tmp"
	# logFile contains the switch configuration: only its owner may read it, and we only keep it when debugging port discovery with -w
	( umask 077; : > "$logFile" )
	if [[ -n "${VERBOSE_PORT_DISCOVERY:-}" ]]; then
		#shellcheck disable=SC2064
		trap "rm -f '$tmpFile'" EXIT
	else
		#shellcheck disable=SC2064
		trap "rm -f '$tmpFile' '$logFile'" EXIT
	fi
	local outStream="/dev/null"
	local options=
	#sleep $(( TIMEOUT + 1 )) # This ensures we leave the switch alone while mca-dump proper is processed;  the next invocation will find the result
 	if [[ -n "${VERBOSE:-}" ]]; then
 		#shellcheck disable=SC2086
 		echo ${SSHPASS_OPTIONS} spawn ssh  ${SSH_PORT} ${VERBOSE_SSH} ${HE_RSA_SSH_KEY_OPTIONS} -o LogLevel=Error -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o LogLevel=Error -o StrictHostKeyChecking=accept-new "${PRIVKEY_OPTION}" "${USER}@${TARGET_DEVICE}"  >&2
 	fi
 	if [[ -n "${VERBOSE_PORT_DISCOVERY:-}" ]]; then
 		options="-d"
 		outStream="/dev/stdout"
 	fi
	#shellcheck disable=SC2086
	timeout --foreground --kill-after=2 "${EXPECT_TIMEOUT}" /usr/bin/expect ${options} > "${outStream}" <<EOD
      set timeout 15
      # wide enough that the commands we send are not wrapped when echoed, or we would not recognize them
      set stty_init "columns 500"

      # From a <switchName># CLI prompt: save the configuration and log out
      proc saveConfiguration { prompt noPagingCommand } {
          global spawn_id
          send -- "\$noPagingCommand\r"
          expect -re "\$noPagingCommand\[\r\n]+"
          expect -- "\$prompt"

          send -- "show run\r"
          expect -re "show run\[\r\n]+"
          log_file -noappend ${logFile};
          expect "interface "
          expect -- "\$prompt"
          log_file;

          send -- "exit\rexit\rexit\r"
          expect -timeout 3 eof
      }

      spawn ${SSHPASS_OPTIONS} ssh  ${SSH_PORT} ${HE_RSA_SSH_KEY_OPTIONS}  -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o LogLevel=Error -o StrictHostKeyChecking=accept-new ${PRIVKEY_OPTION} ${USER}@${TARGET_DEVICE}
      expect -re ".*\r\n.*# $"
	  send -- "cat /etc/board.info | grep board.name | cut -d'=' -f2\r\n"
	  # some switches echo \r\r\n
	  expect -re "cut -d'=' -f2\[\r]*\n"

	  expect {

	  	"USW-Flex\r\n" {
		  log_file -noappend ${logFile};
		  send_log "interface 0/1\r\n"
		  send_log "description 'Port 1'\r\n"
		  send_log "interface 0/2\r\n"
		  send_log "description 'Port 2'\r\n"
		  send_log "interface 0/3\r\n"
		  send_log "description 'Port 3'\r\n"
		  send_log "interface 0/4\r\n"
		  send_log "description 'Port 4'\r\n"
		  log_file;
	  	 }

		# any other model name
		-re "\[^\r\n]+\r\n" { 

			#send -- "stty -echo\r\n"
			#expect -re "stty -echo\r\n.*# $"

			# send "netstat -atn | grep  LISTEN | grep 127.0.0.1 | grep -v :: | awk -F' ' '{print \\\$4}' | awk -F: '{print \\\$2}'\r"
			# expect  {
			# 	-re "^\r\n" 
			# 		{ set port 23 }
			# 	-re "(\[0-9]{1,5})\r\n" 
			# 		{ set port \$expect_out(1,string) }
			# }
			# expect -re ".*# $"

		# less chance of sth going wrong
          set port 2222 

	      set shellPrompt ""
	      expect -re "(\[^\r\n]*# )$" { set shellPrompt \$expect_out(1,string) }
			send -- "telnet 127.0.0.1:\$port\r\n"
			expect -- "telnet 127.0.0.1:\$port\r\n"
			send -- "\r\n"
			expect { 
				"(UBNT) >" { 
					send -- "enable\r\n"
					expect "(UBNT) #" 

					send -- "terminal length 0\r\n"
					expect "(UBNT) #"

					send -- "show run\r\n" 
					log_file -noappend ${logFile};

					expect "Current Configuration:"
					expect "(UBNT) #" 
					send -- "exit\r\n"
					expect "(UBNT) >" 
					send -- "exit\r\n"
				    expect -re ".*# $"
					send -- "exit\r\n"

				}
				# USW-Flex-XG: the CLI is on port 23, and its prompt is <switchName>#
				"onnection refused" {
					send -- "telnet 127.0.0.1 23\r"
					expect "Entering character mode"
					send -- "\r"
					# the prompt may be preceded by an 'erase line' escape sequence
					expect -re "(?:\x1b\\\\\[K)?(\[A-Za-z0-9_.-]+#)$"
					saveConfiguration \$expect_out(1,string) "terminal datadump"
				}
				# USW-Aggregation: there is no telnet but a cli command, and its prompt is <switchName># 
				"not found" {
					send -- "cli\r"
					expect -re "\[\r\n](\[A-Za-z0-9_.-]+# )$" {
						# not in the CLI yet
						if { \$expect_out(1,string) eq \$shellPrompt } exp_continue
						saveConfiguration \$expect_out(1,string) "terminal length 0"
					}
				}
			}
		}
EOD
	local exitCode=$?
	if (( exitCode )); then
		{ 	echo "$(date) $TARGET_DEVICE"; 
			echo "  retrievePortNamesInto failed with code $exitCode";
			echo "Full command was $FULL_ARGS" 
			echo "Use -w to debug port discovery" 
		} >> "${errFile}"
		exit "${exitCode}"
	fi

	if [[ -s "$logFile" ]]; then
		if tr -d '\r' < "$logFile" | awk "$PORT_NAMES_AWK" > "${tmpFile}" && [[ -s "$tmpFile" ]]; then
			mv "${tmpFile}" "${jqFile}"
		else
			echoErr "Empty port names file"
			err=1
		fi
	else
		echoErr "** No Show Run output"
		err=1
	fi
	return "$err"

}

function insertPortNamesIntoJson() {
	local -n out=$1
	local jqProgramFile=$2
	local json=$3
	if [[ -s "${jqProgramFile}" ]]; then	
		if [[ -n "${VERBOSE:-}" ]]; then
			echo "jqProgramFile: "
			cat "${jqProgramFile}"
			echo; echo
		fi
		#shellcheck disable=SC2034
		out=$(echo "${json}" | jq -f "${jqProgramFile}" -r)
		#rm "$jqProgramFile" 2>/dev/null # we now leave it for the next guy
	else
		# expected the first time around: port names are still being discovered in the background
		echoErr "Empty jqProgramFile"
		#shellcheck disable=SC2034
		out=$json
	fi
}

#---------------------------------------------------------------------------------------------------------------------
# mca-dump invocation


function invokeUpToNTimesWithDelay() {
	local count=$1
	local delay=$2
	shift 2
	local returnCode=0
	local invocations
	for (( invocations=1; invocations <= count; invocations++ )); do
		"$@"
		returnCode=$?
		if (( returnCode != RETRIABLE_ERROR || invocations == count )); then break; fi
		# all attempts share the same TIMEOUT
		if (( SECONDS + delay >= TIMEOUT )); then break; fi
		echoErr " Warning: Retrying $1 request"
		sleep "$delay"
	done
	return $returnCode
}

declare CONTROLLER_TIMEOUT=7 # seconds, so that there is time left to connect to the device
# usage: statsFromControllerInto <resultVar> <deviceType>
# With -c, asks siteElf for the statistics that the controller has, in the format of mca-dump, which avoids connecting to the device.
# Fails if they are not available, for any reason: we then connect to the device
function statsFromControllerInto() {
	local -n _stats=$1; _stats=
	local deviceType=$2
	if [[ -z "${CONTROLLER_SITE}" ]]; then return 1; fi
	case "$deviceType" in
		AP | SWITCH | SWITCH_DISCOVERY | SWITCH_FEATURE_DISCOVERY) ;;
		*) return 1 ;;	# the controller does not have all the statistics of the gateways
	esac
	local errors="${TMP_DIR}/controllerErrors" code=0
	local allowed=$(( $(remainingTime) / 2 ))
	if (( allowed > CONTROLLER_TIMEOUT )); then allowed=$CONTROLLER_TIMEOUT; fi
	if (( allowed < 1 )); then allowed=1; fi
	local statsFile="${TMP_DIR}/controllerStats" groupFile="${TMP_DIR}/controllerGroup" group=
	# the pid is that of timeout, and of the process group that it creates
	# to a file, as $() would also wait for the processes that are left behind
	#shellcheck disable=SC2016
	{ SE_BATCH_MODE=1 bash -c 'echo "$$" > "$1"; shift; exec timeout "$@"' _ "$groupFile" \
			--kill-after=1 "$allowed" "${SITE_ELF_DIR:-${HOME}/bin}/unifiDeviceStats.sh" \
			--site="${CONTROLLER_SITE}" --device="${TARGET_DEVICE}" > "$statsFile" 2> "$errors"; } 2>/dev/null	# without the 'Killed' message of bash
	code=$?
	if (( code )); then
		# the timeout of uutils (Ubuntu 26.04) only kills the command: a process that it leaves behind could keep the lock of the site forever
		group=$(cat "$groupFile" 2>/dev/null)
		if [[ "$group" =~ ^[1-9][0-9]+$ ]]; then kill -KILL -- "-$group" 2>/dev/null; fi
	else
		_stats=$(cat "$statsFile")
	fi
	rm -f "$statsFile"
	if (( code )) || [[ -z "$_stats" ]]; then
		_stats=
		CONTROLLER_SITE=	# do not ask again if we retry
		echoErr "no statistics from the controller, connecting to the device instead (status $code): $(head -c 500 "$errors" 2>/dev/null)"
		return 1
	fi
}

function invokeMcaDump() {
	local deviceType=$1
	local jqProgram=$2
	local -n exitCode=$3; exitCode=0
	local -n output=$4; output=
	local -n jsonOutput=$5; jsonOutput=

	local indentOption="--indent 0"


	local delay=1 # the CPU is very wimpy on the USG-lite, ssh into it affects the usage.  Sleeping 2s gets a better CPU read
	case "${deviceType:-}" in 

		AP) 							JQ_OPTIONS='del (.port_table) |
													del(.radio_table[]?.scan_table) | del(.scan_radio_table) |
												    del(.radio_table[]?.spectrum_table) |
												    ( .vap_table[]|= ( .clientCount = ( .sta_table|length ) ) ) | del (.vap_table[]?.sta_table)' ;;
		SWITCH | SWITCH_DISCOVERY)		JQ_OPTIONS='del (.port_table[]?.mac_table?)' ;;
		SWITCH_FEATURE_DISCOVERY)		JQ_OPTIONS="[ { power:  .port_table |  any (  .poe_power >= 0 ) ,\
												total_power_consumed_key_name: \"total_power_consumed\",\
												max_power_key_name: \"max_power\",\
												max_power: .total_max_power,\
												percent_power_consumed_key_name: \"percent_power_consumed\",\
												has_eth1: .has_eth1,\
												has_temperature: .has_temperature,\
												temperature_key_name: \"temperature\",\
													overheating_key_name: \"overheating\",\
												has_fan: .has_fan,\
												fan_level_key_name: \"fan_level\"
												} ]" ;;
		UDMP| USG)						JQ_OPTIONS='del (.dpi_stats) | del(.fingerprints) | del( .network_table[]? |  select ( .address == null ))' ;;
		USG-LITE)						JQ_OPTIONS='del (.dpi_stats) | del(.fingerprints) | del( .network_table[]? |  select ( .address == null ))'
										delay=4 ;;  # the CPU is very wimpy on the USG-lite, ssh into it affects the usage.  Sleeping 2s gets a better CPU read
		*)								echo "Unknown device Type: '${DEVICE_TYPE:-}'"; usage ;;
	esac
	
	local errorFile; errorFile=$(mktemp "${TMP_DIR}/ssh-XXXXXX")
	if statsFromControllerInto output "$deviceType"; then
		: > "${errorFile}"
	else
		#shellcheck disable=SC2086
		output=$(timeout --signal=HUP --kill-after=5 "$(remainingTime)"\
			 ${SSHPASS_OPTIONS} ssh ${SSH_PORT} ${VERBOSE_SSH} ${HE_RSA_SSH_KEY_OPTIONS} ${BATCH_MODE} -o LogLevel=Error -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o StrictHostKeyChecking=accept-new ${PRIVKEY_OPTION} "${USER}@${TARGET_DEVICE}"\
			 ${delay:+sleep ${delay}\;} mca-dump 2> "${errorFile}")
		exitCode=$?
	fi
	local sshErrors; sshErrors=$(cat "${errorFile}")
	rm -f "${errorFile}"
	if [[ -n "${VERBOSE}${VERBOSE_SSH}" && -n "${sshErrors}" ]]; then echoErr "${sshErrors}"; fi
	#shellcheck disable=SC2034
	jsonOutput="${output}"

 	if [[ -n "${VERBOSE:-}" ]]; then
 		echoErr "mcaDump.sh output"
 		echoErr "${jsonOutput}"
	fi
	
	if isTimeoutCode "$exitCode"; then
		output=$(timeoutJsonWithReason "timeout ($exitCode)")
	elif (( exitCode )) || [[ -z "${output}" ]]; then
		output=$(errorJsonWithReason "Remote pb: ${sshErrors} ${output}")
		exitCode=1
	else
		if [[ -n "${JQ_VALIDATOR:-}" ]]; then
			local validation; validation=$(echo "${output}" | jq "${JQ_VALIDATOR}" 2>/dev/null)
			exitCode=$?
			if [[ -z "${validation}"  || "${validation}" == "false" ]] || (( exitCode )); then
				output=$(validationErrorJsonWithReason "validationError: ${JQ_VALIDATOR}")
				exitCode=$RETRIABLE_ERROR
			fi
		fi
		if (( ! exitCode )) && [[ -n "${JQ_OPTION_VALIDATOR:-}" ]]; then
			local optionValidation; optionValidation=$(echo "${output}" | jq "${JQ_OPTION_VALIDATOR}" 2>/dev/null)
			exitCode=$?
			if [[ -z "${optionValidation}" ]] || [[ "${optionValidation}" == "false" ]] || (( exitCode != 0 )); then				
				local message=${OPTION_MESSAGE["${DEVICE_TYPE}"]:-"unknownWarning"}
				output=$(insertWarningIntoJsonOutput "$message" "$output")
			fi			
		fi		
		if (( ! exitCode )); then
			errorFile=$(mktemp "${TMP_DIR}/jq-XXXXXX")
			local jqInput=${output}
			output=
			#shellcheck disable=SC2086
			output=$(echo  "${jqInput}" | jq ${indentOption} "${JQ_OPTIONS}" 2> "${errorFile}")
			exitCode=$?
			if (( exitCode )) || [[ -z "${output}" ]]; then
				local errorMessage; errorMessage="jq ${indentOption} ${JQ_OPTIONS} returned status code $exitCode
					 $(cat "$errorFile")"
				if [[ -n "${VERBOSE:-}" ]]; then errorMessage="${errorMessage}
					 Input was: ${jqInput}"
				fi
				output=$(errorJsonWithReason "${errorMessage}")
				exitCode=1
			fi
			rm -f "${errorFile}" 2>/dev/null
		fi
	fi

	if (( ! exitCode )) && [[ "${DEVICE_TYPE:-}" == 'SWITCH_DISCOVERY' ]]; then
		# do not wait anymore for retrievePortNamesInto
		# this will ensure we don't time out, but sometimes we will use an older file
		# wait 
		errorFile=$(mktemp "${TMP_DIR}/jq-XXXXXX")
		local jqInput="${output}"
		output=
		# no pipe here: output would be set in a subshell and lost
		insertPortNamesIntoJson output "${jqProgram}" "${jqInput}" > "${errorFile}" 2>&1
		local code=$?
		if [[ -n "${VERBOSE:-}" ]]; then cat "${errorFile}" >&2; fi
		if (( code )) || [[ -z "${output}" ]]; then
			output=$(errorJsonWithReason "insertPortNamesIntoJson failed with error code $code; $(cat "$errorFile")")
			exitCode=1
		fi
		rm "${errorFile}" 2>/dev/null
	fi
	return "$exitCode"
}


#------------------------------------------------------------------------------------------------


function usage() {

	local error="${1:-}"
	if [[ -n "${error}" ]]; then
		echo "${error}"
		echo
	fi
	
	cat <<- EOF
	Usage ${0}  -i privateKeyPath -p <passwordFilePath> -u user -v -d targetDevice [-t AP|SWITCH|SWITCH_FEATURE_DISCOVERY|SWITCH_DISCOVERY|UDMP|UDMP_FAN_DISCOVERY|USG|USG-LITE]
	  -i specify private public key pair path
	  -p specify password file path to be passed to sshpass -f. Note if both -i and -p are provided, the password file will be used
	  -u SSH user name for Unifi device
	  -d IP or FQDN for Unifi device
	  -P alternate port for SSH connection
	  -t Unifi device type
	  -v verbose and non compressed output
	  -w verbose output for port discovery
	  -x extreme debugging
	  -o <timeout> max timeout (3s minimum)
	  -O echoes debug and timing info to /tmp/mcaDumpShort.log; errors are always echoed to /tmp/mcaDumpShort.err
	  -V <jqExpression> Provide a JQ expression that must return a non empty output to validate the results. A json error is returned otherwise
	  -b run SSH in batch mode (do not ask for passwords)
	  -c <site> get the statistics of switches and access points from the controller of that siteElf site, and only connect to the device if that fails
	EOF
	exit 1
}

# true if Zabbix passed the macro name through because it is not set
function isUnresolvedMacro() {
	local value=$1
	local macro=$2
	[[ "$value" == "{\$${macro}}" ]]
}

declare DEFAULT_TIMEOUT=15
declare MIN_TIMEOUT=3
# We give the device 1s less than our caller's timeout, so that we have time to report.
# Anything that is not a number of seconds, like an unresolved macro, gets the default
function timeoutFromOption() {
	local seconds=$DEFAULT_TIMEOUT
	if [[ "$1" =~ ^([0-9]+)s?$ ]]; then seconds=$(( 10#${BASH_REMATCH[1]} )); fi
	if (( seconds < MIN_TIMEOUT )); then seconds=$MIN_TIMEOUT; fi
	echo $(( seconds - 1 ))
}

#------------------------------------------------------------------------------------------------

declare SSHPASS_OPTIONS=
declare PRIVKEY_OPTION=
declare PASSWORD_FILE_PATH=
declare VERBOSE_OPTION=
declare TIMEOUT=15
declare VERBOSE_SSH=
declare SSH_PORT=
declare TARGET_DEVICE_PORT=
declare logFile="/tmp/mcaDumpShort.log"
declare errFile="/tmp/mcaDumpShort.err"
declare ECHO_OUTPUT=
declare VERBOSE=
declare FULL_ARGS="$0 $*"
declare BATCH_MODE=
declare CONTROLLER_SITE=

while getopts 'i:u:t:hd:vp:wm:o:OV:U:P:c:ebx' OPT
do
  case $OPT in
    i) 	# the macro is legitimately not set when using a password file
    	if ! isUnresolvedMacro "${OPTARG}" UNIFI_SSH_PRIV_KEY_PATH; then
    		PRIVKEY_OPTION="-i "${OPTARG}
    	fi ;;
    u) 	USER=${OPTARG} ;;
    t) 	DEVICE_TYPE=${OPTARG} ;;
    d) 	TARGET_DEVICE=${OPTARG} ;;
    P) 	TARGET_DEVICE_PORT=${OPTARG} ;;
    c) 	if ! isUnresolvedMacro "${OPTARG}" UNIFI_CONTROLLER_SITE; then CONTROLLER_SITE=${OPTARG}; fi ;;
    v) 	export VERBOSE=true ;;
    p) 	PASSWORD_FILE_PATH=${OPTARG} ;;
    w) 	VERBOSE_PORT_DISCOVERY=true ;;
    m) 	logFile=${OPTARG} ;;
    o) 	TIMEOUT=$(timeoutFromOption "${OPTARG}") ;;
    O) 	ECHO_OUTPUT=true ;;
    V) 	JQ_VALIDATOR=${OPTARG} ;;
    x)	set -x ;;
    b) 	BATCH_MODE="-o BatchMode=yes" ;;
    e) 	echo -n "$(errorJsonWithReason "simulated error")"; exit 1 ;;
    U)  if [[ -n "${OPTARG}" ]] &&  [[ "${OPTARG}" != "{\$UNIFI_VERBOSE_SSH}" ]]; then
    		export VERBOSE_SSH="${OPTARG}"
    	fi ;;
    *) usage ;;
  esac
done

declare EXIT_CODE=0
declare OUTPUT=
declare JSON_OUTPUT=



if [[ -n "${ECHO_OUTPUT:-}" ]]; then
	START_TIME=$(date +%s)
fi

if [[ -n "${VERBOSE:-}" ]]; then
        export VERBOSE_OPTION="-v"
fi

if [[ -z "${TARGET_DEVICE:-}" ]]; then
	usage "Please specify a target device with -d"
fi

if [[ -z "${DEVICE_TYPE:-}" ]]; then
	usage "Please specify a device type with -t"
fi

if [[ "${TARGET_DEVICE_PORT}" == "{\$UNIFI_SSH_PORT}" ]]; then
	TARGET_DEVICE_PORT=""
fi
if [[ -n "${TARGET_DEVICE_PORT}" ]]; then
	if (( TARGET_DEVICE_PORT == 0 )) || (( TARGET_DEVICE_PORT < 0 )) || (( TARGET_DEVICE_PORT > 65535 )); then
		echo "Please specify a valid port with -P ($TARGET_DEVICE_PORT was specified)" >&2
		usage
	fi
	if (( TARGET_DEVICE_PORT != 10050 )); then
		SSH_PORT="-p ${TARGET_DEVICE_PORT}"
	fi
fi


if [[ -z "${USER:-}" ]]; then
	echo "Please specify a username with -u" >&2
	usage
fi
if isUnresolvedMacro "${USER}" UNIFI_USER; then
	errorJsonWithReason "Please set the {\$UNIFI_USER} macro in zabbix > Administration"
	exit 1
fi


if [[ -z "${JQ_VALIDATOR:-}" ]]; then
	JQ_VALIDATOR=${VALIDATOR_BY_TYPE["${DEVICE_TYPE}"]:-}
fi
declare JQ_OPTION_VALIDATOR=${OPTIONAL_VALIDATOR_BY_TYPE["${DEVICE_TYPE}"]:-}


# {$UNIFI_SSHPASS_PASSWORD_PATH} means the macro didn't resolve in Zabbix
if [[ -n "${PASSWORD_FILE_PATH}" ]] && [[ "${PASSWORD_FILE_PATH}" != "{\$UNIFI_SSHPASS_PASSWORD_PATH}" ]]; then 
	if ! [[ -f "${PASSWORD_FILE_PATH}" ]]; then
		echo "Password file not found '$PASSWORD_FILE_PATH'"
		exit 1
	fi
	SSHPASS_OPTIONS="sshpass -f ${PASSWORD_FILE_PATH} ${VERBOSE_OPTION}"
	PRIVKEY_OPTION=
fi

declare TMP_DIR
if ! TMP_DIR=$(mktemp -d /tmp/mca-dump-short-XXXXXX 2>/dev/null); then
	errorJsonWithReason "Could not create a temporary directory in /tmp"
	exit 1
fi
trap cleanup EXIT
makeLogsPrivate
truncateLogs # cleanup does not run if we get a SIGKILL

declare JQ_PROGRAM="${SWITCH_DISCOVERY_DIR}/switchPorts-${TARGET_DEVICE}.jq"
if [[ ${DEVICE_TYPE:-} == 'SWITCH_DISCOVERY' ]]; then
	startSwitchDiscovery "$JQ_PROGRAM"  # asynchronously discover port names
	EXIT_CODE=$?
fi

SECONDS=0	# see remainingTime
if (( EXIT_CODE == 0 )); then
	case "${DEVICE_TYPE}" in
		UDMP_FAN_DISCOVERY)	fanDiscovery EXIT_CODE OUTPUT ;;
		*)					invokeUpToNTimesWithDelay 2 0 invokeMcaDump "$DEVICE_TYPE" "$JQ_PROGRAM" EXIT_CODE OUTPUT JSON_OUTPUT ;;
	esac
fi


if [[ -n "${ECHO_OUTPUT:-}" ]]; then
	END_TIME=$(date +%s)
	DURATION=$((  END_TIME - START_TIME   ))
	echo "$(date): ${TARGET_DEVICE}:${TARGET_DEVICE_PORT:-} ${DEVICE_TYPE} ${JQ_VALIDATOR:-} : ${DURATION}s - $EXIT_CODE" >> "${logFile}" 
	if [[ -n "${ECHO_OUTPUT:-}" ]]; then
		echo -n "${OUTPUT}" >> "${logFile}" 
		echo >> "${logFile}"
	fi
fi

if (( EXIT_CODE )); then
	echoErr "${OUTPUT}" 
	echoErr "${JSON_OUTPUT}" 
fi

echo "${OUTPUT}"

exit $EXIT_CODE


