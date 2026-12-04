#!/bin/bash
### The previous line signals to the vim editor that it should use its 'bash' editing mode when editing this file

###  Wsprdaemon:   A robust  decoding and reporting system for  WSPR 

###    Copyright (C) 2020-2024  Robert S. Robinett
###
###    This program is free software: you can redistribute it and/or modify
###    it under the terms of the GNU General Public License as published by
###    the Free Software Foundation, either version 3 of the License, or
###    (at your option) any later version.
###
###    This program is distributed in the hope that it will be useful,
###    but WITHOUT ANY WARRANTY; without even the implied warranty of
###    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
###    GNU General Public License for more details.
###
###    You should have received a copy of the GNU General Public License
###    along with this program.  If not, see <https://www.gnu.org/licenses/>.

### Default to getting Phl's 9/2/23 18:00 PDT sources
declare KA9Q_RADIO_DIR="${WSPRDAEMON_ROOT_DIR}/ka9q-radio"
declare KA9Q_TEMPLATE_FILE="${WSPRDAEMON_ROOT_DIR}/radiod@rx888-wsprdaemon-template.conf"

declare KA9Q_RADIO_ROOT_DIR="${WSPRDAEMON_ROOT_DIR}/ka9q-radio"
declare KA9Q_RADIO_WD_RECORD_CMD=$(which wd-record)
if [[ -n "${KA9Q_RADIO_WD_RECORD_CMD}" ]]; then
    wd_logger 2 "Found ${KA9Q_RADIO_WD_RECORD_CMD}"
else
    KA9Q_RADIO_WD_RECORD_CMD="${KA9Q_RADIO_ROOT_DIR}/wd-record"
    wd_logger 1 "Can't find wd-record, so default to ${KA9Q_RADIO_WD_RECORD_CMD}"
fi

# 11/15/24 - Scott N5TNL enhanced wd-record to output wav files with 32bit float samples
# wd-record has some new command line options. -p enables float32 wav output (without the -p it'll do int wav files). You'll probably have to also pass -c (channels) and -S (sample rate) because the float
# encoded RTP streams don't include the right bits to ID channel count and sample rate.
declare KA9Q_RADIO_WD_RECORD_CMD_FLOAT_ARGS="${KA9Q_RADIO_WD_RECORD_CMD_FLOAT_ARGS--p -c 1 -S 12000}"

### As of 1/12/2026 WD runs the wd-record command in ka9q-radio comes from Scott instead of a custom version of pcmrecord.
### So KA9Q_RADIO_PCMRECORD_CMD should really be KA9Q_RADIO_WD_RECORD_CMD, but there are too many places that would need to be changed
declare KA9Q_RADIO_PCMRECORD_CMD="${KA9Q_RADIO_WD_RECORD_CMD}"

declare ka9q_receivers
get_ka9q_receivers "ka9q_receivers"
if [[ -z "${ka9q_receivers}" ]]; then
    wd_logger 2 "There are no KA9Q receivers defined in wsprdaemon.conf, so there is no need to setup for them"
    return 0
fi

wd_logger 2 "We are running on a server which will host and/or receeive streams from KA9Q SDRs"

function find-pcmrecord()
{
    if [[ ! -x "${KA9Q_RADIO_PCMRECORD_CMD}" ]]; then
        wd_logger 1 "ERROR: can't find the needed ${KA9Q_RADIO_PCMRECORD_CMD}"
        exit 1
    fi
    wd_logger 1 "Found ${KA9Q_RADIO_PCMRECORD_CMD}"
    return 0
}

declare KA9Q_RADIO_TUNE_CMD="${KA9Q_RADIO_ROOT_DIR}/tune"
declare KA9Q_DEFAULT_CONF_NAME="rx888-wsprdaemon"
declare KA9Q_RADIOD_CONF_DIR="/etc/radio"
declare KA9Q_RADIOD_LIB_DIR="/var/lib/ka9q-radio"

### These are the libraries needed by KA9Q, but it is too hard to extract them from the Makefile, so I just copied them here
declare KA9Q_RADIO_LIBS_NEEDED="curl rsync build-essential libusb-1.0-0-dev libusb-dev libncurses-dev libfftw3-dev libbsd-dev libhackrf-dev \
             libopus-dev libairspy-dev libairspyhf-dev librtlsdr-dev libiniparser-dev libavahi-client-dev portaudio19-dev libopus-dev \
             libnss-mdns mdns-scan avahi-utils avahi-discover libogg-dev python3-soundfile libcsv-dev"

declare KA9Q_RADIO_ROOT_DIR="${WSPRDAEMON_ROOT_DIR}/ka9q-radio"     ### Where WD installs KA9Q-radio
declare KA9Q_RADIO_WISDOM_FILE_PATH="/var/lib/ka9q-radio/wisdom"    ### This is the preferred wisdom file used by KA9Q-radio, and the file created and/or updated each time WD starts
declare FFTW_SYSTEM_WISDOM_FILE_PATH="/etc/fftw/wisdomf"            ### The FFTW looko here too and WD ensures they are the some 
declare FFTW_REFERENCE_WISDOM_DIR="${WSPRDAEMON_ROOT_DIR}/wisdom"    ### Wisdom measured once on a quiet machine, one file per FFTW build string, so no site has to measure it under load

declare GIT_LOG_OUTPUT_FILE="${WSPRDAEMON_TMP_DIR}/git_log.txt"

###  function wd_logger() { echo $@; }        ### Only for use when unit testing this file

### Ensure that the set of source code in a git-managed directory is what you want
### Returns:  0 => already that COMMIT, so no change     1 => successfully checked out that commit COMMIT, else 2,3,4 ERROR in trying to execute
function pull_commit(){
    local git_directory=$1
    local desired_git_sha=$2
    local git_project=${git_directory##*/}
    local rc

    if [[ ! -d ${git_directory} ]]; then
        wd_logger 1 "ERROR: project '${git_directory}' does not exist"
        return 2
    fi

    if [[ ${desired_git_sha} =~ main|master ]]; then
        wd_logger 2 "Loading the most recent '${desired_git_sha}' COMMIT for project ${git_project}"
        (
        cd "${git_directory}" || exit 2

        # Fetch from origin.  With no DNS / no network this fails: keep the copy already on disk
        # rather than aborting the whole WD start (K9TRV, 2026-09-06).
        if ! git fetch origin; then
            echo "git fetch origin failed (no network or DNS?), so keeping the installed ${git_project} as it is"
            exit 3
        fi

        # Check if update is needed
        if [ "$(git rev-parse HEAD)" == "$(git rev-parse origin/${desired_git_sha})" ]; then
            exit 0  # No changes needed
        else
            # Changes needed - attempt update which cleans out all .o and other files and dirs which are not used in the new commit
            if rm -f Makefile && git reset --hard "origin/${desired_git_sha}" && git clean -fdx ; then
                exit 1  # Success with changes
            else
                exit 2  # Error during update
            fi
        fi
        ) >& git.log
        rc=$? 
        case ${rc} in
            0)
                wd_logger 2 "Git made no changes"
                ;;
            1)
                wd_logger 2 "Git successfully updated this project"
                ;;
            3)
                wd_logger 1 "WARNING: could not fetch ${git_project} from github (no network or DNS?), so running with the copy already installed"
                rc=0
                ;;
            *)
                wd_logger 1 "ERROR: rc=${rc}, so failed to update to latest commit:\n$(< git.log)"
                ;;
        esac
        return ${rc}
    fi

    ### desired COMMIT SHA was specified
    local git_root="main"  ### Now github's default.  older projects like wsprdaemon have the root 'master'
    if [[ ${git_project} == "ft8_lib" ]]; then
         git_root="master"
    fi

    local current_commit_sha
    get_current_commit_sha current_commit_sha ${git_directory}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'get_current_commit_sha current_commit_sha ${git_directory}' => ${rc}"
        return 3
    fi
    if [[ "${current_commit_sha}" == "${desired_git_sha}" ]]; then
        wd_logger 2 "Current git COMMIT in ${git_directory} is the expected ${current_commit_sha}"
        return 0
    fi
    wd_logger 2 "Current git commit COMMIT in ${git_directory} is ${current_commit_sha}, not the desired COMMIT ${desired_git_sha}, so update the code from git"
    ### The desired commit is often already in the local clone (a WD update moved the pin to an older or already
    ### fetched commit).  Then no network is needed, which matters on a site without DNS (K9TRV, 2026-09-06).
    if ! ( cd ${git_directory} && git cat-file -e "${desired_git_sha}^{commit}" 2>/dev/null ); then
        wd_logger 2 "First 'git checkout ${git_root}'"
        ( cd ${git_directory}; git restore . ; git checkout ${git_root} )  >& git.log
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'git checkout ${git_root}' => ${rc}.  git.log:\n $(< git.log)"
            return 4
        fi
        wd_logger 2 "Then 'git pull' to be sure the code is current"
        ( cd ${git_directory}; git pull ) >& git.log
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'git pull' in ${git_directory} => ${rc} (no network or DNS?), and commit ${desired_git_sha} is not in the local clone, so ${git_project} stays at ${current_commit_sha}. git.log:\n$(< git.log)"
            return 5
        fi
    fi
    wd_logger 2 "Finally 'git checkout ${desired_git_sha}, which is the COMMIT we want"
    ### 'git restore .' first: a WD patch applied to the previous pin (ka9q-radio-patches/) leaves modified files,
    ### and 'git checkout <sha>' refuses to overwrite them (N8UR-BL-1, 2026-09-06: the pin bump failed and, worse,
    ### WD then refused to start at all).  Patches are re-applied to the new checkout at build time.
    ( cd ${git_directory}; git restore . ; git clean -fdx; git checkout ${desired_git_sha} ) >& git.log
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'git checkout ${desired_git_sha}' => ${rc} git.log:\n$(< git.log)"
        return 6
    fi
    wd_logger 1 "Successfully updated the ${git_directory} directory to COMMIT ${desired_git_sha}"
    return 1
}

##############
function wd_get_config_value() {
    local __return_variable_name=$1
    local return_variable_type=$2

    wd_logger 3 "Find the value of the '${return_variable_type}' from the config settings in the WD.conf file"

    if ! declare -p WSPR_SCHEDULE &> /dev/null ; then
        wd_logger 1 "ERROR: the array WSPR_SCHEDULE has not been declared in the WD.conf file"
        return 1
    fi
    local -A receiver_reference_count_list=()
    local schedule_index
    for (( schedule_index=0; schedule_index < ${#WSPR_SCHEDULE[@]}; ++schedule_index )); do
        local job_line="${WSPR_SCHEDULE[${schedule_index}]}"
        wd_logger 3 "Getting the names and counts of radios defined for job ${schedule_index}: ${job_line}"
        local job_line_list=( ${job_line} )
        local job_field
        for job_field in ${job_line_list[@]:1}; do
            local job_receiver=${job_field%%,*}
            ((receiver_reference_count_list["${job_receiver}"]++))
            wd_logger 3 "Found receiver ${job_receiver} referenced in job ${job_field} has been referenced ${receiver_reference_count_list["${job_receiver}"]} times"
        done
    done
    local largest_reference_count=0
    local most_referenced_receiver
    local receiver_name
    for receiver_name in "${!receiver_reference_count_list[@]}"; do
        if [[ ${receiver_reference_count_list[${receiver_name}]} -gt ${largest_reference_count} ]]; then
            largest_reference_count=${receiver_reference_count_list[${receiver_name}]}
             most_referenced_receiver="${receiver_name}"
        fi
    done
    wd_logger 3 "Found the most referenced receiver in the WSPR_SCHEDULE[] is '${most_referenced_receiver}' which was referenced in ${largest_reference_count} jobs"

    if ! declare -p RECEIVER_LIST >& /dev/null ; then
        wd_logger 1 "ERROR: the RECEIVER_LIST array is not declared in WD.conf"
        return 2
    fi
    local receiver_index
    for (( receiver_index=0; receiver_index < ${#RECEIVER_LIST[@]}; ++receiver_index )); do
        local receiver_line_list=( ${RECEIVER_LIST[${receiver_index}]} )
        local receiver_name=${receiver_line_list[0]}
        local receiver_call=${receiver_line_list[2]}
        local receiver_grid=${receiver_line_list[3]}

        if [[ ${receiver_name} == ${most_referenced_receiver} ]]; then
            case ${return_variable_type} in
                CALLSIGN)
                    eval ${__return_variable_name}=\${receiver_call}
                    wd_logger 2 "Receiver ${receiver_name} is reporting as ${receiver_call} to return variable ${__return_variable_name}"
                    return 0
                    ;;
                LOCATOR)
                    eval ${__return_variable_name}=\${receiver_grid}
                    wd_logger 2 "Assigned ${__return_variable_name}=${receiver_grid}"
                    return 0
                    ;;
                ANTENNA)
                    #local receiver_description=$( sed -n "/${receiver_name}.*${receiver_grid}/s/${receiver_name}.*${receiver_grid}//p"  ${WSPRDAEMON_CONFIG_FILE} )
                    local receiver_line=$( grep "\"${receiver_name} .*${receiver_grid}"  ${WSPRDAEMON_CONFIG_FILE} )
                    local antenna_description
                    if [[ -n "${ANTENNA_DESCRIPTION-}" ]]; then
                         antenna_description="${ANTENNA_DESCRIPTION}"
                         wd_logger 2 "Found the description ANTENNA_DESCRIPTION='${ANTENNA_DESCRIPTION}' in WD.conf"
                    elif [[ "${receiver_line}" =~ \#.*ANTENNA: ]]; then
                        antenna_description="${receiver_line##*\#*ANTENNA:}"
                        shopt -s extglob
                        antenna_description="${antenna_description##+([[:space:]])}"    ### trim off leading white space
                        wd_logger 2 "Found the description '${antenna_description}' in line: ${receiver_line}"
                    else
                        antenna_description="No antenna information"
                        wd_logger 2 "Can't find comments about receiver ${receiver_call}, so use 'No antenna information'"
                    fi

                    eval ${__return_variable_name}="\${antenna_description}"
                    wd_logger 2 "Assigned ${__return_variable_name}=${antenna_description}"
                    return 0
                    ;;
                *)
                    wd_logger 1 "ERROR: invalid return_variable_type='${return_variable_type}"
                    return 0
            esac
        fi
    done
    wd_logger 1 "ERROR: can't find ${return_variable_type} config information"
    return 1
}

### Assumes ka9q-radio has been successfully installed and setup to run
function get_conf_section_variable() {
    local __return_variable_name=$1
    local conf_file_name=$2
    local conf_section=${3^^}  ### forces to UPPER CASE
    local conf_variable_name=$4

    wd_logger 2 "__return_variable_name-$__return_variable_name, conf_file_name=$conf_file_name, conf_section=$conf_section, conf_variable_name=$conf_variable_name"
    local conf_dir_name="${conf_file_name}.d"
    if [[ -d ${conf_dir_name} ]]; then
        wd_logger 2 "Search for variable '${conf_variable_name}' in section '${conf_section}' among the files found in ${conf_dir_name}"
        local files_list=( $(find ${conf_dir_name} -maxdepth 1 -type f ! -name '*~' ) )
        if (( ${#files_list[@]} == 0 )); then
            wd_logger 1 "ERROR: can't find any files in ${conf_dir_name}"
            return 1
        fi
        if [[ ${conf_section:0:3} == "FT8" ]]; then
            wd_logger 2 "Perform special search for FT8 sections since there are multiple sections which start '[FT8-....]'"
            conf_section="FT8.*"
        fi
        local files_with_section_list=( $(grep -i -l "^\[${conf_section}\]" ${files_list[@]} ) )
        case ${#files_with_section_list[@]} in
            0)
                wd_logger 1 "ERROR: can't find a file with section '${conf_section}' in ${conf_dir_name}"
                return 1
                ;;
            1)
                conf_file_name=${files_with_section_list[0]}
                wd_logger 2 "Found section '${conf_section}' in ${conf_file_name}"
                ;;
            *)
                 wd_logger 1 "ERROR: found ${#files_with_section_list[@]} files with a section '${conf_section}': ${files_with_section_list[*]}"
                return 1
                ;;
        esac
        ### conf_file_name has been changed to that of the conf_file_name.d/NNN file which contans the desired section/variable
    fi
    if [[ ! -f ${conf_file_name} ]] ; then
        wd_logger 1 "ERROR: config file '${conf_file_name}' doesn't exist"
         return 1
    fi
    ### Only a line that is JUST a section header (optionally followed by a comment) starts a section.  The unanchored
    ### "\[.*FT8\]" matched the stray prose line "[FT8] and [FT4] only the section that starts first ..." that two
    ### 2026-09-06 template edits left behind, so the 'section' had no 'data =' line and WD died with the cryptic
    ### "force_abort: unbound variable" instead of reporting the broken conf file (OE3GBB, 2026-09-09).
    local section_lines=$( grep -i -E -A 40 "^[[:space:]]*\[[^]]*${conf_section}\][[:space:]]*(#.*)?$" ${conf_file_name} | awk '/^[[:space:]]*\[/ {++count} count == 2 {exit} {print}' )
    if [[ -z "${section_lines}" ]]; then
        wd_logger 1 "ERROR:  couldn't find section '\[${conf_section}\]' in  ${conf_file_name}"
        return 1
    fi
    wd_logger 2 "Got section '\[.*${conf_section}\]' in  ${conf_file_name}:\n${section_lines}"
    ### Anchor to line start so a COMMENTED example line (e.g. "# data = ft8-pcm.local") is not
    ### matched -- on such a line $3 is "=", not the value, which corrupted ft8-decode.conf into
    ### "MCAST==" + a stray value line and silently killed FT8 recording (K6FOD, 2026-09-02).
    local section_variable_value=$( echo "${section_lines}" | awk "/^[[:space:]]*${conf_variable_name}[[:space:]]*=/ { print \$3 }" )
    if [[ -z "${section_variable_value}" ]]; then
        wd_logger 1 "ERROR: couldn't find variable ${conf_variable_name} in ${conf_section} section of config file  ${conf_file_name}"
        return 1
    fi
        
    eval ${__return_variable_name}="\${section_variable_value}"
    wd_logger 2 "Returned the value '${section_variable_value}' of variable '${conf_variable_name}' in '${conf_section}' section of config file '${conf_file_name}' to variable '${__return_variable_name}'"
    return 0
}

function get_current_commit_sha() {
    local __return_commit_sha_variable=$1
    local git_directory=$2
    local rc

    if [[ ! -d ${git_directory} ]]; then
        wd_logger 1 "ERROR: directory '${git_directory}' doesn't exist"
        return 1
    fi
    wd_logger 2 "Getting git commit from  ${git_directory}"
    ( cd ${git_directory}; git log >& ${GIT_LOG_OUTPUT_FILE} )
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'cd ${git_directory}; git log' => ${rc}:\n$(head ${GIT_LOG_OUTPUT_FILE})"
        echo ${force_abort}
    fi
    local commit_sha=$( awk '/commit/{print $2; exit}' ${GIT_LOG_OUTPUT_FILE} )
    if [[ -z "${commit_sha}" ]]; then
        wd_logger 1 "ERROR: 'git log' output does not contain a line with 'commit' in it"
        echo ${force_abort}
    fi
    wd_logger 2 "'git log' is returning the current commit COMMIT = ${commit_sha}"
    eval ${__return_commit_sha_variable}=\${commit_sha}
    return 0
}

function ka9q-get-configured-radiod() {
    local -n __return_radio_conf_file_name=$1

    local ka9q_conf_file_name

    if [[ -n  "${KA9Q_CONF_NAME-}" ]]; then
        ka9q_conf_file_name=${KA9Q_RADIOD_CONF_DIR}/radiod@${KA9Q_CONF_NAME}.conf
        if [[ ! -f ${ka9q_conf_file_name} ]]; then
            wd_logger 1 "ERROR: The conf file ${ka9q_conf_file_name} specified by KA9Q_CONF_NAME=${KA9Q_CONF_NAME} doesn't exist"
            exit 1
        fi
        wd_logger 1 "In WD.conf found KA9Q_CONF_NAME='${KA9Q_CONF_NAME}' => ${ka9q_conf_file_name}"
        __return_radio_conf_file_name="${ka9q_conf_file_name}"
        return 0
    fi

    local _radiod_conf_file_list=$( ps aux | awk '!/awk/ && /\/sbin\/radiod /{print $NF}' | sort -u )
    if [[ -n "${_radiod_conf_file_list}" ]]; then
        local _radiod_conf_file_count=$(wc -l <<< "${_radiod_conf_file_list}")
        local _radiod_conf_file_name
        if (( _radiod_conf_file_count > 1 )); then
            ### ka9q-radio decodes FT8/FT4 from ONE stream, so a multi-RX888 site must always resolve to the same
            ### radiod.  'ps' lists processes in start order, so the old 'head -1' followed whichever instance came
            ### up first and could silently move FT8/FT4 from one receiver to the other across a restart.  Prefer
            ### WD's own default conf name when that radiod is running, else the alphabetically first, which puts
            ### on5kq-rx1 ahead of on5kq-rx2.  A site that wants another one sets KA9Q_CONF_NAME in wsprdaemon.conf.
            _radiod_conf_file_name=$( grep -m1 "/radiod@rx888-wsprdaemon\.conf$" <<< "${_radiod_conf_file_list}" )
            [[ -z "${_radiod_conf_file_name}" ]] && _radiod_conf_file_name=$( head -1 <<< "${_radiod_conf_file_list}" )
            wd_logger 1 "WARNING: found ${_radiod_conf_file_count} running radiod instances:\n${_radiod_conf_file_list}\nOnly the FT4/FT8 streams of '${_radiod_conf_file_name}' are decoded.  Set KA9Q_CONF_NAME in wsprdaemon.conf to choose a different one."
        else
            _radiod_conf_file_name="${_radiod_conf_file_list}"
        fi
        wd_logger 2 "Found radiod is running and configured by ${_radiod_conf_file_name}"
        __return_radio_conf_file_name="${_radiod_conf_file_name}"
        return 0
    fi

    wd_logger 2 "radiod isn't running, so find the conf file to use"
    ka9q_conf_file_name=${KA9Q_RADIOD_CONF_DIR}/radiod@rx888-wsprdaemon.conf
    wd_logger 2 "Found that KA9Q_CONF_NAME has not been defined in WD.conf, so use the default radiod conf file ${ka9q_conf_file_name}"
    if [[ ! -f ${ka9q_conf_file_name} ]]; then
        wd_logger 1 "ERROR: KA9Q_CONF_NAME was not defined in WD.conf, but the default ${ka9q_conf_file_name} doesn't exist"
        exit 1
    fi
    wd_logger 2 "The default radiod conf file ${ka9q_conf_file_name} has been found"
    __return_radio_conf_file_name="${ka9q_conf_file_name}"
    wd_logger 2 "Assigned ${!__return_radio_conf_file_name}='${ka9q_conf_file_name}'"
    return 0
}

### Checks that the radiod config file is set with the desired low = 1300, high = 1700 and fix them if they were set to 100, 5000 by WD 3.1.4
function ka9q_conf_file_bw_check() {
    local conf_name=$1

    local running_radiod_conf_file=$( sudo systemctl status | grep -v awk | awk '/\/etc\/radio\/radiod.*conf/{print $NF}' | grep "${conf_name}" )
    if [[ -z "${running_radiod_conf_file}" ]]; then
        wd_logger 1 "radiod@${conf_name} is not running on this server"
        return 0
    fi
    local rx_audio_low=$( awk '/^low =/{print $3;exit}' ${running_radiod_conf_file})     ### Assume that the first occurence of '^low' and '^high' is in the [WSPR] section
    local rx_audio_high=$( awk '/^high =/{print $3;exit}' ${running_radiod_conf_file})
    wd_logger 2 "In ${running_radiod_conf_file}: low = ${rx_audio_low}, high = ${rx_audio_high}"

    if [[ -z "${rx_audio_low}" || -z "${rx_audio_high}" ]]; then
        wd_logger 1 "ERROR: can't find the expected low and/or high settings in ${running_radiod_conf_file}"
        return 1
    fi
    local rx_needs_restart="no"
    if [[ "${rx_audio_low}" != "1300" ]]; then
        wd_logger 1 "WARNING: found low = ${rx_audio_low}, so changing it to the desired value of 1300"
        sed -i "0, /^low =/{s/low = ${rx_audio_low}/low = 1300/}"  ${running_radiod_conf_file}      ### Only change the first 'low = ' line in the conf file
        rx_needs_restart="yes"
    fi
    if [[ "${rx_audio_high}" != "1700" ]]; then
        wd_logger 1 "WARNING: found high = ${rx_audio_high}, so changing it to the desired value of 1700"
        sed -i "0, /^high/{s/high = ${rx_audio_high}/high = 1700/}"  ${running_radiod_conf_file}
        rx_needs_restart="yes"
    fi
    if [[ ${rx_needs_restart} == "no" ]]; then
        wd_logger 2 "No changes needed"
    else
        wd_logger 1 "Restarting the radiod service"
        local radiod_service_name=${running_radiod_conf_file##*/}
        radiod_service_name=${radiod_service_name/.conf/.service}
        sudo systemctl restart ${radiod_service_name}
    fi
    return 0
}

### Parses the data fields in the first line with the word 'STAT' in it into the global associative array ka9q_status_list()
declare KA9Q_MIN_LINES_IN_USEFUL_STATUS=20
declare KA9Q_GET_STATUS_TRIES=${KA9Q_GET_STATUS_TRIES-1}
declare KA9Q_METADUMP_WAIT_SECS=${KA9Q_METADUMP_WAIT_SEC-15}       ### low long to wait for a 'metadump...&' to complete
declare -A ka9q_status_list=()

### Resolve a channel's radiod-assigned SSRC from its RF frequency by reading the live status stream.
### radiod's SSRC is an opaque handle: older radiod derived it as round(freq_khz), but recent ka9q-radio
### assigns SSRCs that are NOT a function of frequency, so the SSRC must be looked up, never computed.
### 'metadump' with no --ssrc dumps every active channel, each STAT line carrying '[18] SSRC <n>' and
### '[33] RF <hz>'; we sample that, cache the freq->SSRC map (stable for the life of radiod), and match the
### target frequency.  Works on both old and new radiod.  Falls back to round(freq_khz) only if the channel
### can't be found in the status stream, so behavior is never worse than before.
###  ka9q_resolve_ssrc _ssrc_return_var  ${receiver_ip_address}  ${receiver_freq_khz}
declare KA9Q_SSRC_MAP_CACHE_FILE_NAME="./ka9q_ssrc_map.cache"
declare MAX_KA9Q_SSRC_MAP_AGE_SECONDS=${MAX_KA9Q_SSRC_MAP_AGE_SECONDS-3600}   ### the freq<->SSRC map is stable for the life of radiod
declare KA9Q_SSRC_ENUM_COUNT=${KA9Q_SSRC_ENUM_COUNT-100}                      ### status packets to sample when enumerating all channels
declare KA9Q_SSRC_ENUM_TIMEOUT_SECS=${KA9Q_SSRC_ENUM_TIMEOUT_SECS-8}         ### cap on the enumeration metadump

function ka9q_resolve_ssrc() {
    declare -n __ssrc_ret="$1"
    local receiver_ip_address="$2"
    local receiver_freq_khz="$3"
    local target_freq_hz
    target_freq_hz=$( gawk -v k="${receiver_freq_khz}" 'BEGIN{ printf "%.0f", k*1000 }' )
    local fallback_ssrc
    fallback_ssrc=$( printf "%.0f" "${receiver_freq_khz}" )    ### legacy round(freq_khz), used only if the lookup fails

    ### (Re)build the cached freq->SSRC map when it is missing, stale, or lacks this frequency.
    local need_refresh="no"
    if [[ ! -f ${KA9Q_SSRC_MAP_CACHE_FILE_NAME} ]]; then
        need_refresh="yes"
    else
        local map_age=$(( $(printf "%(%s)T") - $(stat -c %Y ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}) ))
        if (( map_age > MAX_KA9Q_SSRC_MAP_AGE_SECONDS )) || ! gawk -v f="${target_freq_hz}" '$1==f{found=1} END{exit !found}' ${KA9Q_SSRC_MAP_CACHE_FILE_NAME} ; then
            need_refresh="yes"
        fi
    fi
    if [[ ${need_refresh} == "yes" ]]; then
        wd_logger 2 "Enumerating radiod channels on ${receiver_ip_address} to build the freq->SSRC map"
        timeout ${KA9Q_SSRC_ENUM_TIMEOUT_SECS} metadump --count ${KA9Q_SSRC_ENUM_COUNT} ${receiver_ip_address} 2>/dev/null \
            | gawk 'match($0, /\[18\] SSRC ([0-9,]+)/, a) && match($0, /\[33\] RF ([0-9,]+)/, b) {
                        ssrc=a[1]; gsub(/,/, "", ssrc); rf=b[1]; gsub(/,/, "", rf); print rf, ssrc }' \
            | sort -un > ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}.tmp
        if [[ -s ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}.tmp ]]; then
            mv ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}.tmp ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}
        else
            wd_logger 1 "WARNING: 'metadump --count ${KA9Q_SSRC_ENUM_COUNT} ${receiver_ip_address}' returned no SSRC/RF pairs"
            rm -f ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}.tmp
        fi
    fi

    local resolved_ssrc=""
    if [[ -f ${KA9Q_SSRC_MAP_CACHE_FILE_NAME} ]]; then
        resolved_ssrc=$( gawk -v f="${target_freq_hz}" '$1==f{print $2; exit}' ${KA9Q_SSRC_MAP_CACHE_FILE_NAME} )
    fi
    if [[ -z "${resolved_ssrc}" ]]; then
        wd_logger 1 "WARNING: could not resolve an SSRC for ${target_freq_hz} Hz from radiod status on ${receiver_ip_address}; falling back to round(freq_khz)=${fallback_ssrc}"
        __ssrc_ret="${fallback_ssrc}"
        return 1
    fi
    wd_logger 2 "Resolved ${target_freq_hz} Hz -> SSRC ${resolved_ssrc} on ${receiver_ip_address}"
    __ssrc_ret="${resolved_ssrc}"
    return 0
}

###  ka9q_get_metadump ${receiver_ip_address} ${receiver_freq_hz} ${status_log_file}
function ka9q_get_metadump() {
    local receiver_ip_address=$1
    local receiver_freq_khz=$2
    local status_log_file=$3

    local got_status="no"
    local timeout=${KA9Q_GET_STATUS_TRIES}
    ### radiod's SSRC is an opaque handle that need not track frequency (older radiod used round(freq_khz);
    ### recent ka9q-radio assigns non-frequency SSRCs).  Resolve the channel's real SSRC from the live status
    ### stream rather than computing it, so status queries work on both radiod conventions.
    local metadump_ssrc
    ka9q_resolve_ssrc metadump_ssrc "${receiver_ip_address}" "${receiver_freq_khz}"
    while [[ "${got_status}" == "no" && ${timeout} -gt 0 ]]; do
        (( --timeout ))
        wd_logger 2 "Spawning 'metadump --newline --count 2 --ssrc ${metadump_ssrc}  ${receiver_ip_address} > ${status_log_file} &' and waiting ${KA9Q_METADUMP_WAIT_SECS} seconds for it to complete"

        local metadump_pid
        metadump --newline --count 2 --ssrc ${metadump_ssrc}  ${receiver_ip_address} > ${status_log_file} &
        metadump_pid=$!

        local i
        for (( i=0; i<${KA9Q_METADUMP_WAIT_SECS}; ++i)); do
            if ! kill -0 ${metadump_pid} 2> /dev/null; then
                wd_logger 2 "metadump pid ${metadump_pid} has exited after ${i} seconds, collecting status"
                break
            fi
            wd_logger 2 "Waiting another second for metadump pid ${metadump_pid} to finish"
            sleep 1
        done
        wait ${metadump_pid} 2>/dev/null
        rc=$?

        if [[ ${i} -lt ${KA9Q_METADUMP_WAIT_SECS} ]]; then
            wd_logger 2 "'metadump..&' finished after ${i} seconds of waiting"
        else
            wd_logger 2 "ERROR: timing out after ${i} seconds of waiting for 'metadump..&' to terminate itself, so killing its pid ${metadump_pid}:\n$(< ${status_log_file})"
            kill  ${metadump_pid} 2>/dev/null
            rc=124
        fi

        if (( rc )); then
            wd_logger 1 "ERROR: failed to get any status stream information from 'metadump --newline --count 2 --ssrc ${receiver_freq_khz}  ${receiver_ip_address} > ${status_log_file} &':\n$(< ${status_log_file})"
        else
            local status_log_line_count=$(wc -l <  ${status_log_file} )

            if (( status_log_line_count > KA9Q_MIN_LINES_IN_USEFUL_STATUS )); then
                wd_logger 2 "Got useful status file"
                got_status="yes"
            else
                wd_logger 1 "ERROR: There are only ${status_log_line_count} lines, not the expected ${KA9Q_MIN_LINES_IN_USEFUL_STATUS} or more lines in ${status_log_file}:\n$(< ${status_log_file})\nSo try metadump again"
            fi
        fi
    done
    if [[ "${got_status}" == "no" ]]; then
        wd_logger 2 "ERROR: couldn't get useful status after ${KA9Q_GET_STATUS_TRIES}"
        return 1
    else
        wd_logger 2 "Got new status from:  'metadump -s ${receiver_freq_khz}  ${receiver_ip_address} > ${status_log_file}'"
        return 0
    fi
 }

function ka9q_parse_metadump_file_to_status_file() {
    local metadump_log_file=${1}
    local metadump_status_file=${2}

    wd_logger 2 "Parse last STAT line in ${metadump_log_file}"

    local last_stat_line=$(grep "STAT"  ${metadump_log_file} | tail -n 1)
    wd_logger 2  "Last STAT line:  ${last_stat_line}" 

    local last_stat_line_list=(${last_stat_line})

    local last_stat_line_date="${last_stat_line_list[@]:0:6}"
    local last_stat_line_epoch=$(date -d "${last_stat_line_date}" +%s)
    local last_stat_line_host="${last_stat_line_list[6]}"
    local last_stat_line_data="${last_stat_line_list[@]:8}"

    wd_logger 2  "Last STAT date:  ${last_stat_line_date}  === epoch ${last_stat_line_epoch}" 
    wd_logger 2  "Last STAT host:  ${last_stat_line_host}" 
    wd_logger 2  "Last STAT data:  '${last_stat_line_data}'" 

    > ${metadump_status_file}.tmp    ### create or truncate the output file
    local parsed_status_line="${last_stat_line_data}"
    while [[ -n "${parsed_status_line}" ]]; do
        local leading_status_field="${parsed_status_line%% \[*}"
        echo "${leading_status_field}" >> ${metadump_status_file}.tmp
        wd_logger 2 "Got leading_status_field=${leading_status_field}"
        local no_left_parens="${parsed_status_line#\[}"
        if ! [[ ${no_left_parens} =~ \[ ]]; then
            wd_logger 2 "No '[' left after stripping the first one.  So we are done parsing"
           break
        fi
        parsed_status_line="[${parsed_status_line#* \[}"
    done
    sort -t '[' -k2n  ${metadump_status_file}.tmp >  ${metadump_status_file}
    rm -f ${metadump_status_file}.tm
}

function ka9q_parse_status_value() {
    declare -n ___return_var="$1"
    local status_file=$2
    local search_val="$3"

    ### Parsing metadump's status report lines has proved to be a RE challenge since some lines include a subset of other status report lines
    ### Also each line starts with its enum value '[xxx]' while some lines include a '/'.  This sed expression avoids problems with '/' by delimiting the 's' seach 
    ### and replace command fields with ';' which isn't found in any of the current status lines
    if [[ ! -f  ${status_file} ]]; then
        wd_logger 1 "ERROR: can't find  ${status_file}"
        ___return_var=""
        return 1
    fi
    local search_results
    search_results=$( sed -n -e "s#^\[[0-9]*\] ${search_val}##; t print; b; :print; p; q" "${status_file}" 2> sed.stderr | xargs )
    local rc=$? ; if (( rc )); then
    wd_logger 1 "ERROR: 'sed -n -e 's#^\[[0-9]*\] ${search_val}##; t print; b; :print; p; q' ${status_file}'=> ${rc}:\n$(<sed.stderr)"
        ___return_var=""
        return 1
    fi
    if [[ -s sed.stderr ]]; then
        wd_logger 1 "ERROR: 'sed -n -e 's#^\[[0-9]*\] ${search_val}##; t print; b; :print; p; q' ${status_file}'=> ${rc}, but sed.stderr has:\n$(<sed.stderr)"
    fi

    if [[ -z "${search_results}" ]]; then
        wd_logger 1 "ERROR: can't find '${search_val}' in ${status_file}"
        ___return_var=""
        return 2
    fi
    wd_logger 2 "Found search string '${search_val}' in line and returning '${search_results}'"
    ___return_var="${search_results}"
    return 0
}

### To avoid executing multiple calls to 'metadump' cache its ouput in ./ka9q_status.log.  Each channel needs one of these
declare KA9Q_METADUMP_CACHE_FILE_NAME="./ka9q_status.log"
declare MAX_KA9Q_STATUS_FILE_AGE_SECONDS=${MAX_KA9Q_STATUS_FILE_AGE_SECONDS-5 }

function ka9q_get_current_status_value() {
    declare -n __return_var="$1"
    local receiver_ip_address=$2
    local receiver_freq_khz=$3
    local search_val="$4"
    local rc

    local status_log_file="${KA9Q_METADUMP_CACHE_FILE_NAME}"   ### each receiver+channel will have status fields unique to it, so there needs to be a file for each of them
    local status_log_file_epoch=0

    if [[ -f  ${status_log_file} ]]; then
        status_log_file_epoch=$(stat -c %Y ${status_log_file} ) 
    fi
    local current_epoch=$(printf "%(%s)T")

    if [[ $((  current_epoch - status_log_file_epoch )) -lt ${MAX_KA9Q_STATUS_FILE_AGE_SECONDS} ]]; then
        wd_logger 2 "Getting value from ${KA9Q_METADUMP_CACHE_FILE_NAME} which is less than  ${MAX_KA9Q_STATUS_FILE_AGE_SECONDS} seconds old"
    else
        wd_logger 2 "Updating ${status_log_file}"
        ka9q_get_metadump ${receiver_ip_address} ${receiver_freq_khz} ${status_log_file}
        rc=$? ; if ((  rc )); then
            wd_logger 1 "ERROR: failed to update ${status_log_file}"
            return ${rc}
        fi
    fi

    local value_found
    ka9q_parse_status_value "value_found"  ${status_log_file} "${search_val}"
    rc=$? ; if (( rc )); then
        ### The cached freq->SSRC map is only "stable for the life of radiod": after a radiod restart a channel whose
        ### frequency is listed in several sections (8 m in [WSPR]/[FT8]/[FT4]) can come back under a different SSRC
        ### (40680 -> 40682 at ZD8GB, 2026-09-06), and every status poll then fails until the map ages out.  Drop the
        ### map so the next poll re-resolves the SSRC from radiod's status stream.
        rm -f ${KA9Q_SSRC_MAP_CACHE_FILE_NAME}
        wd_logger 1 "ERROR: failed to get new status for ssrc ${ssrc:-?}; dropped ${KA9Q_SSRC_MAP_CACHE_FILE_NAME} so the SSRC is re-resolved on the next poll"
        return ${rc}
    fi
    
    wd_logger 2 "Returning '${value_found}'"

    __return_var="${value_found}"
    return 0
}

function ka9q_status_service_test() {
    local ad_value
    local rc

    ka9q_get_current_status_value ad_value wspr-pcm.local 14095600  "A/D overrange:"
    rc=$?
    if [[ ${rc} -ne 0 ]]; then
        printf "'ka9q_get_current_status_value (ad_value wspr-pcm.local 14095600 \"A/D overrange:\") ' => ${rc}\n"
        exit ${rc}
    fi
     printf "'ka9q_get_current_status_value (ad_value wspr-pcm.local 1409660  \"A/D overrange:\") ' returned '${ad_value}'\n"
     return -1
}
# ka9q_status_service_test
# exit

#!/bin/bash
# script to install the latest version of ka9q-web
# should be run from BASEDIR (i.e. /home/wsprdaemon/wsprdaemon) and it assumes
# that ka9q-radio has already been built in the ka9q-radio directory

#shopt -s -o nounset          ### bash stops with error if undeclared variable is referenced
#set -euo pipefail

#  function wd_logger() { echo $@; }        ### Only for use when unit testing this file
#  function is_uint() { return 0; }

function ka9q-get-conf-file-name() {
    local __return_pid_var_name=$1
    local __return_conf_file_var_name=$2

    local ka9q_ps_line
    ka9q_ps_line=$( ps aux | grep "sbin/radiod .*radiod@" | grep -v grep | head -n 14)

    if [[ -z "${ka9q_ps_line}" ]]; then
        wd_logger 1 "The ka9q-radiod service is not running"
        return 1
    fi
    local ka9q_pid_value
    ka9q_pid_value=$(echo "${ka9q_ps_line}" | awk '{print $2}')
    if [[ -z "${ka9q_pid_value}" ]]; then
        wd_logger 1 "ERROR: couldn't extract the pid value from this ps' line: '${ka9q_ps_line}"
        return 2
    fi
    if ! is_uint  "${ka9q_pid_value}" ]]; then
        wd_logger 1 "ERROR: couldn't extract a PID(unsigned integer) from the 2nd field of this ps' line: '${ka9q_ps_line}"
        return 3
    fi
    eval ${__return_pid_var_name}=\"\${ka9q_pid_value}\"

    local ka9q_conf_file
    ka9q_conf_file=$(echo "${ka9q_ps_line}" | awk '{print $NF}')
    if [[ -z "${ka9q_conf_file}" ]]; then
        wd_logger 1 "ERROR: couldn't extract the conf file path from this ps' line: '${ka9q_ps_line}"
        return 2
    fi
    eval ${__return_conf_file_var_name}=\"\${ka9q_conf_file}\"
    wd_logger 1 "Found pid =${ka9q_pid_value} and conf_file = '${ka9q_conf_file}'"
    return 0
}

#declare test_pid=foo
#declare test_file_name=bar
#ka9q-get-conf-file-name  test_pid test_file_name
#echo "Gpt pid = ${test_pid} amd conf_file = '${test_file_name}'"
#exit

function ka9q-get-status-dns() {
    declare -n ___return_status_dns_var_name=$1

    local ka9q_web_pid
    local ka9q_web_conf_file
    local rc

    local conf_web_dns
    get_config_file_variable "conf_web_dns" "KA9Q_WEB_DNS"
    if [[ -n "${conf_web_dns-}" ]]; then
        wd_logger 1 "Found KA9Q_WEB_DNS='$conf_web_dns' in WD.conf, so set KA9Q-web to display that"
        ___return_status_dns_var_name="${conf_web_dns}"
        return 0
    else
        wd_logger 1 "Found no KA9Q_WEB_DNS='<DNS_URL>' in WD.conf, so lookup on the LAN using the avahi DNS service"
    fi

    ka9q-get-conf-file-name  "ka9q_web_pid"  "ka9q_web_conf_file"
    rc=$? ; if (( rc == 0 )); then
        wd_logger 1 "'ka9q-get-conf-file-name  "ka9q_web_pid"  "ka9q_web_conf_file"' => ${ka9q_web_conf_file}"
    else
        wd_logger 1 "Can't get ka9q-get-conf-file-name, so no local radiod is running. See if radiod is running remotely"
        avahi-browse -t -r _ka9q-ctl._udp 2> /dev/null | grep hf.*.local | sort -u  > avahi-browse.log
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'avahi-browse -t -r _ka9q-ctl._udp ' -> ${rc}"
            return 1
        fi
        wd_logger 2 "'avahi-browse -t -r _ka9q-ctl._udp 2> /dev/null | grep hf.*.local | sort -u  > avahi-browse.log' => $rc.  avahi-browse.log=>'$(<  avahi-browse.log)'"
        local status_dns_list=( $( sed -n 's/.*\[\(.*\)\].*/\1/p'  avahi-browse.log ) )
        wd_logger 1 "{#status_dns_list[@]} = ${#status_dns_list[@]}, status_dns_list[] = '${status_dns_list[*]}'"
        case ${#status_dns_list[@]} in
            0)
                wd_logger 1 "Can't find any hf...local streams"
                 return 1
                 ;;
             1)
                 wd_logger 1 "Found one radiod outputing '${status_dns_list[0]}', so there must be an active radiod service running remotely"
                 ___return_status_dns_var_name="${status_dns_list[0]}"
                 return 0
                 ;;
             *)
                 local wd_logger_print_arg=$(printf "Found ${#status_dns_list[@]} radiod servers running on this LAN:\n${status_dns_list[*]}\nChose which to display by adding a line like this to wsprdemon.conf:\nKA9Q_WEB_DNS=\"${status_dns_list[0]}\"")
                 echo -e "$wd_logger_print_arg" >&2     ### wd_logger output goes into the daemon.log file, so echo this to stderr so the user sees it 
                 wd_logger 1 "Multiple DNS:\n$wd_logger_print_arg"
                 return 1
                 ;;
         esac

    fi

    local ka9q_web_conf_temp_file_path="/tmp/ka9q_web_conf.txt"
    local ka9q_web_conf_dir="${ka9q_web_conf_file}.d"
    if [[ -d ${ka9q_web_conf_dir} ]] ; then
        wd_logger 1 "Getting conf lines from ${ka9q_web_conf_dir}/*"
        cat ${ka9q_web_conf_dir}/* > ${ka9q_web_conf_temp_file_path}
    elif [[ -z "${ka9q_web_conf_file}" || ! -f "${ka9q_web_conf_file}" ]]; then
        wd_logger 1 "Can't find the conf file '${ka9q_web_conf_file}' for radiod"
        echo ${force_abort}
    else
        cp -p ${ka9q_web_conf_file}  ${ka9q_web_conf_temp_file_path}
    fi

    local ka9q_radiod_dns
    ka9q_radiod_dns=$( grep -A 20 "\[global\]" "${ka9q_web_conf_temp_file_path}" |  awk '/^status =/{print $3}' )
    if [[ -z "${ka9q_radiod_dns}" ]]; then
        wd_logger 1 "Can't find the 'status =' line in '${ka9q_web_conf_temp_file_path}'"
        echo ${force_abort}
    fi
    wd_logger 1 "Found the radiod status DNS = '${ka9q_radiod_dns}'"
    ___return_status_dns_var_name="${ka9q_radiod_dns}"
    return 0
}

#declare test_dns=foo
#ka9q-get-status-dns "test_dns" 
#echo "Gpt status DNS = '${test_dns}'"
#exit

declare KA9Q_WEB_CMD="/usr/local/sbin/ka9q-web"

declare KA9Q_WEB_TITLE="${KA9Q_WEB_TITLE-}"
if [[ -z "${KA9Q_WEB_TITLE}" ]]; then
    declare ANTENNA_DESCRIPTION="${ANTENNA_DESCRIPTION-<ANTENNA_NOT_DEFINED>}"
    if [[ -n "${WSPRNET_REPORTER_ID-}" && -n "${REPORTER_GRID-}" ]]; then
        KA9Q_WEB_TITLE="${WSPRNET_REPORTER_ID}_@${REPORTER_GRID}_${ANTENNA_DESCRIPTION}"
    else
        KA9Q_WEB_TITLE="<REPORTER_AND_GRID_NOT_DEFINED>"
    fi
fi

declare ka9q_service_daemons_list=(
    "hf1.local 8081 WW0WWV"
)

### This is called by the watchdog daemon.
###
### When KA9Q_WEB_SYSTEMD="yes" is set in wsprdaemon.conf, the ka9q-web UIs are run
### as per-RX888 systemd services (ka9q-web@<name>.service) instead of by WD, so this
### daemon just idles and does NOT launch a competing ka9q-web.  This is the way to
### run one web UI per RX888 at a multi-RX888 site.
###
### When KA9Q_WEB_SYSTEMD is unset/"no", the original WD behavior is used: a single
### ka9q-web on ${KA9Q_WEB_IP_PORT-8081} for the WD-managed radiod.
function ka9q_web_daemon() {
    wd_logger 1 "Starting"

    if [[ "${KA9Q_WEB_SYSTEMD-no}" == "yes" ]]; then
        wd_logger 1 "KA9Q_WEB_SYSTEMD=yes in WD.conf => ka9q-web is managed by systemd units (ka9q-web@*.service), not by WD.  Idling this daemon."
        while true; do
            wd_sleep 60
        done
    fi

    while true; do
        local rc
        wd_logger 1 "Starting loop by checking for DNS of status stream"

        local ka9q_radiod_status_dns=""
        while [[ -z "$ka9q_radiod_status_dns" ]]; do
            ka9q-get-status-dns "ka9q_radiod_status_dns" #>& /dev/null
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: ka9q-get-status-dns()  => ${rc}"
            fi
            if [[ -z "${ka9q_radiod_status_dns}" ]]; then
                wd_logger 1 "ERROR: can't find ka9q_radiod_status_dns, so sleep for 5 seconds and try again"
                sleep 5
            fi
        done
        ka9q_service_daemons_list=()
        ka9q_service_daemons_list[0]="${ka9q_radiod_status_dns} ${KA9Q_WEB_IP_PORT-8081} ${KA9Q_WEB_TITLE-NOT_DEFINED}"  ### This is hack to get this one service implementation working

        local i
        for (( i=0; i < ${#ka9q_service_daemons_list[@]}; ++i )); do
            local  ka9q_service_daemon_info="${ka9q_service_daemons_list[i]}"
            ### Split into exactly three fields, the last of which takes the REST of the line, so a title
            ### containing spaces arrives whole.  This used to pass ${ka9q_service_daemon_info} UNQUOTED,
            ### which word-split it: only the first word of the title ever reached $3 and every word after
            ### it was dropped without a murmur, because the function reads $1..$3 and nothing else.
            ### That is why KA9Q_WEB_TITLE had to be written with underscores instead of spaces.  It was
            ### costing real titles: G4ZFQ's '<G4ZFQ>_@<IO90IR>_<Wellgood Loop>' reached ka9q-web as
            ### '-n <G4ZFQ> @<IO90IR> <Wellgood', with 'Loop>' silently gone.
            local daemon_status_dns daemon_ip_port daemon_title
            read -r daemon_status_dns daemon_ip_port daemon_title <<< "${ka9q_service_daemon_info}"

            wd_logger 1 "Running 'ka9q_web_service_daemon '${ka9q_service_daemon_info}'"
            ka9q_web_service_daemon "${daemon_status_dns}" "${daemon_ip_port}" "${daemon_title}"          ### These should be spawned off
            rc=$?
            wd_logger 1 "ERROR: ka9q_web_service_daemon $ka9q_service_daemon_info => $rc.  Sleep 5 and run it aagain"
            sleep 5
        done
    done
}

### We could spawn multiple q-web daemons, so I've coded for this to be a spawned daemom.  But for now WD supports only one KA9Q-web daemon per server
function ka9q_web_service_daemon() {
    local status_dns_name=$1             ### Where to get the spectrum stream (e.g. hf.local)
    local server_ip_port=$2              ### On what IP port to offer the UI
    local server_description="${3:-}"    ### KA9Q_WEB_TITLE, if defined.
    ### A title may now be written with spaces in wsprdaemon.conf -- the caller no longer word-splits it.
    ### The '_' to ' ' conversion stays for the confs that already use the underscore convention, and
    ### because WD's own default title is still joined with underscores
    ### ("${WSPRNET_REPORTER_ID}_@${REPORTER_GRID}_${ANTENNA_DESCRIPTION}").  The cost is that a title
    ### cannot contain a literal underscore; spaces are the way to write one now.
    server_description="${server_description//_/ }" ### Replace all '_' with ' '

    while true; do
        if [[ ! -x ${KA9Q_WEB_CMD} ]]; then
            wd_logger 1 "ERROR: can't find '${KA9Q_WEB_CMD}'. Sleep and check again"
            #exit 1
            wd_sleep 3
            continue
        fi
        local daemon_log_file="ka9q_web_service_${server_ip_port}.log"
        wd_logger 1 "Got status_dns_name='${status_dns_name}', IP port = ${server_ip_port}, server description = '${server_description}'"

        ### A ka9q-web left behind by an earlier WD (e.g. one started from a shell, which 'wdz' did not kill before 2026-09-06)
        ### holds the port, and this loop then spawns a ka9q-web that exits at once, every 6 seconds, forever (N8UR).  ss only
        ### reports the pid for our own user's processes, so a foreign owner just gets reported.
        local port_owner_pid port_owner_cmd
        port_owner_pid=$( ss -ltnpH "sport = :${server_ip_port}" 2>/dev/null | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2 )
        if [[ -n "${port_owner_pid}" ]]; then
            port_owner_cmd=$( ps -o comm= -p ${port_owner_pid} 2>/dev/null )
            if [[ "${port_owner_cmd}" == "ka9q-web" ]]; then
                wd_logger 1 "ERROR: a ka9q-web not started by this WD (pid ${port_owner_pid}) holds IP port ${server_ip_port}, so kill it and start our own"
                kill ${port_owner_pid}
                wd_sleep 2
            else
                wd_logger 1 "ERROR: IP port ${server_ip_port} is held by '${port_owner_cmd}' (pid ${port_owner_pid}), so ka9q-web can't run on it.  Sleep 60 and check again"
                wd_sleep 60
                continue
            fi
        fi

        # Conditionally add -n "${server_description}" if KA9Q_WEB_TITLE is defined
        if [[ -n "${server_description}" ]]; then
            ${KA9Q_WEB_CMD} -m ${status_dns_name} -p ${server_ip_port} -n "${server_description}" >& ${daemon_log_file}
        else
            ${KA9Q_WEB_CMD} -m ${status_dns_name} -p ${server_ip_port} >& ${daemon_log_file}
        fi

        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: '${KA9Q_WEB_CMD} -m ${status_dns_name} -p ${server_ip_port} -n '${server_description}' => ${rc}:\n$(<  ${daemon_log_file})"
        fi
        wd_logger 1 "Sleeping for 5 seconds before restarting"
        wd_sleep 5
    done
}

#function test_ka9q-web-setup() {
#     ka9q-web-setup
#}
# test_ka9q-web-setup

### Remove the obsolete CHU time-station frequencies (3330/7850/14670 kHz - the CHU stations went off the air in
### 2026) from the WWV-IQ channel of a radiod conf file.  Section-aware in-place edit, with a timestamped backup.
### Idempotent: once the CHU frequencies are gone this makes no further changes to the file.
### This deliberately does NOT add bands.  WD should not change which bands a site receives without being asked.
### Returns: 0 = already current (no change), 1 = file was changed (caller should restart radiod), 2 = error/not found.
function wd_reconcile_radiod_band_list() {
    local conf_file=$1
    if [[ ! -f ${conf_file} ]]; then
        wd_logger 2 "radiod conf '${conf_file}' not found yet; skipping band-list reconcile"
        return 2
    fi
    local tmp_file
    tmp_file=$(mktemp) || return 2
    ### Match WHOLE space-separated tokens.  A bare gsub(/7850000/,"") also matches INSIDE a longer
    ### frequency -- it turned "17850000" (17.85 MHz) into "1" -- so split the quoted list and compare
    ### each token exactly.
    gawk '
        /^[[:space:]]*\[/ { section=$0 }
        /^[[:space:]]*freq[[:space:]]*=/ {
            ### Any section whose name ENDS in WWV-IQ, not just the bare [WWV-IQ].  A multi-receiver host
            ### names one per receiver, and /\[WWV-IQ\]/ matches none of them because the "[" has to sit
            ### immediately before the W: KFS-MAIN carries [KFS-NW-WWV-IQ] [KFS-OMNI-WWV-IQ]
            ### [KFS-SE-WWV-IQ] [KFS-SW-WWV-IQ] alongside [WWV-IQ], all of them enabled, and only the last
            ### was ever cleaned - so radiod went on producing dead CHU channels for four KFS receivers.
            if (section ~ /WWV-IQ\][[:space:]]*$/ && match($0, /"[^"]*"/)) {
                inner = substr($0, RSTART + 1, RLENGTH - 2)
                n = split(inner, tok, /[[:space:]]+/)
                out = ""
                for (i = 1; i <= n; i++) {
                    if (tok[i] == "")                                                       continue
                    if (tok[i] == "3330000" || tok[i] == "7850000" || tok[i] == "14670000")  continue
                    out = (out == "" ? tok[i] : out " " tok[i])
                }
                $0 = substr($0, 1, RSTART) out substr($0, RSTART + RLENGTH - 1)
            }
        }
        { print }
    ' "${conf_file}" > "${tmp_file}"
    if cmp -s "${conf_file}" "${tmp_file}"; then
        rm -f "${tmp_file}"
        wd_logger 2 "radiod band list in ${conf_file} is already current (no CHU frequencies)"
        return 0
    fi
    wd_logger 1 "Updating radiod band list in ${conf_file}: removing the obsolete CHU frequencies (3330/7850/14670 kHz) from every WWV-IQ section"
    sudo cp -p "${conf_file}" "${conf_file}.bak.$(date +%Y%m%d-%H%M%S)"
    if sudo cp "${tmp_file}" "${conf_file}"; then
        rm -f "${tmp_file}"
        return 1
    fi
    wd_logger 1 "ERROR: failed to write reconciled radiod conf '${conf_file}'"
    rm -f "${tmp_file}"
    return 2
}

### Echo the text of a radiod conf as radiod sees it: the conf file itself and every file in its conf.d directory
### (editor ~ backups excluded).  Either may be missing.
function wd_radiod_conf_text() {
    local conf_file=$1
    [[ -f ${conf_file} ]] && cat "${conf_file}"
    if [[ -d ${conf_file}.d ]]; then
        find "${conf_file}.d" -type f ! -name '*~' -print0 2>/dev/null | sort -z | xargs -0 -r cat
    fi
    return 0
}

### Echo the value of 'variable' in '[section]' of the radiod conf text on stdin: comments, quotes and spaces removed,
### lower-cased.  Section names are matched exactly and case-insensitively, as radiod's iniparser does.
function wd_radiod_conf_value() {
    local section=$1 variable=$2
    awk -v s="${section,,}" -v v="${variable,,}" '
        /^[[:space:]]*\[/ { line = tolower($0); sub(/^[[:space:]]*\[/, "", line); sub(/\].*/, "", line); in_s = (line == s); next }
        in_s {
            line = $0; sub(/[#;].*/, "", line)
            if (match(line, /^[[:space:]]*[^=[:space:]]+[[:space:]]*=/)) {
                name = tolower(line); sub(/[[:space:]]*=.*/, "", name); gsub(/[[:space:]]/, "", name)
                if (name == v) { val = line; sub(/^[^=]*=/, "", val); gsub(/["[:space:]]/, "", val); print tolower(val); exit }
            }
        }'
}

### Echo the front end a radiod conf drives: 'rx888', 'airspyhf', 'airspy', 'rtlsdr', 'sdrplay', ...
### radiod names its hardware section with [global] 'hardware = <section>', and that section's 'device =' says which
### driver runs it, so 'hardware = myradio' with '[myradio] device = airspyhf' is an Airspy HF+.  Echoes nothing when
### the conf names no hardware.
###
### WD used to assume every radiod is an RX888: on every start it set gain, description and samprate in an [rx888]
### section, and when a conf had none it aborted with "expected section [rx888] doesn't exist".  KD2OM's Airspy HF+,
### which ka9q-radio runs perfectly well, could therefore never be started by WD (reported 2026-12-04).
function wd_radiod_hardware_type() {
    local conf_file=$1
    local conf_text hw_section device
    conf_text=$( wd_radiod_conf_text "${conf_file}" )
    hw_section=$( wd_radiod_conf_value global hardware <<< "${conf_text}" )
    [[ -z ${hw_section} ]] && return 0
    device=$( wd_radiod_conf_value "${hw_section}" device <<< "${conf_text}" )
    echo "${device:-${hw_section}}"
}

### Return 0 if a job in WSPR_SCHEDULE (directly or through a MERG receiver) records the stream named in $1,
### e.g. 'wwv-iq.local', which is how WD's WWV IQ / GRAPE jobs reach radiod's [WWV-IQ] channel group.
function wd_schedule_uses_stream() {
    local stream=${1,,}
    local active_receivers rx rx_address
    get_list_of_active_real_receivers active_receivers
    for rx in ${active_receivers}; do
        rx_address=$( get_receiver_ip_from_name "${rx}" 2>/dev/null )
        [[ ${rx_address,,} == "${stream}" ]] && return 0
    done
    return 1
}

### Standard check: remove obsolete CHU time-station entries (the CHU stations went off air in 2026) from
### WSPR_SCHEDULE[] in WD.conf.  Edits WD.conf in place with a timestamped backup, and only applies the change if
### the result still parses (bash -n).  WD re-sources WD.conf every cycle, so the change takes effect without a
### restart.  Idempotent: once the CHU entries are gone this makes no further changes, so WD stops touching the
### user's config file.  This deliberately does NOT add bands -- WD should not change a site's schedule unasked.
### Returns: 0 = already current, 1 = changed, 2 = error.
function wd_reconcile_wspr_schedule() {
    local conf_file=${1-${WSPRDAEMON_CONFIG_FILE}}
    [[ -f ${conf_file} ]] || { wd_logger 1 "ERROR: WD.conf '${conf_file}' not found"; return 2; }
    local tmp_file
    tmp_file=$(mktemp) || return 2
    gawk '
    {
        l = $0
        if (l ~ /,CHU_/) { gsub(/[[:space:]]*[A-Za-z0-9_]+,CHU_[0-9]+(,[A-Za-z0-9:]+)?/, "", l) }   # drop CHU entries
        print l
    }' "${conf_file}" > "${tmp_file}"
    if cmp -s "${conf_file}" "${tmp_file}"; then
        rm -f "${tmp_file}"
        wd_logger 2 "WSPR_SCHEDULE in ${conf_file} is already current (no CHU entries)"
        return 0
    fi
    if ! bash -n "${tmp_file}" 2>/dev/null ; then
        wd_logger 1 "ERROR: reconciled ${conf_file} failed 'bash -n'; leaving WD.conf unchanged"
        rm -f "${tmp_file}"
        return 2
    fi
    wd_logger 1 "Updating WSPR_SCHEDULE in ${conf_file}: removing the obsolete CHU time-station entries"
    cp -p "${conf_file}" "${conf_file}.bak.$(date +%Y%m%d-%H%M%S)"
    cp "${tmp_file}" "${conf_file}"
    rm -f "${tmp_file}"
    return 1
}

### Return the RX888 ADC sample rate (Hz) from the [rx888] section of the radiod conf.  This sets the Nyquist limit for
### which bands radiod can produce.  Defaults to 129600000 (the standard rate) if it can't be read.
function wd_get_radiod_samprate_hz() {
    local conf_name="${KA9Q_CONF_NAME:-${KA9Q_DEFAULT_CONF_NAME}}"
    local conf_file="${KA9Q_RADIOD_CONF_DIR}/radiod@${conf_name}.conf"
    local samprate=""
    if [[ -f ${conf_file} ]]; then
        samprate=$( awk '/^\[rx888\]/{f=1;next} /^\[/{f=0} f && /^[[:space:]]*samprate[[:space:]]*=/{s=$0; gsub(/[^0-9]/,"",s); print s; exit}' "${conf_file}" )
    fi
    if [[ -z "${samprate}" ]] || (( samprate < 1000000 )); then
        samprate=129600000
    fi
    echo "${samprate}"
}

### Return 0 (true) if the given WSPR band's frequency is at/below the radiod ADC Nyquist (radiod can produce the stream),
### 1 (false) if it is above Nyquist and therefore cannot be produced - e.g. 8m (40.68 MHz) / 6m (50.29 MHz) when the RX888
### samprate is 64.8 Msps (Nyquist 32.4 MHz) rather than 129.6 Msps.  Unknown bands return 0 (don't block).
function wd_ka9q_band_is_producible() {
    local band=$1
    local band_khz
    band_khz=$( get_wspr_band_freq_khz "${band}" )
    [[ -n "${band_khz}" ]] || return 0
    local band_hz samprate_hz nyquist_hz
    band_hz=$( awk -v k="${band_khz}" 'BEGIN{ printf "%.0f", k*1000 }' )
    samprate_hz=$( wd_get_radiod_samprate_hz )
    nyquist_hz=$(( samprate_hz / 2 ))
    (( band_hz <= nyquist_hz )) && return 0
    return 1
}

### This function is executed once the ka9q-radio dirrectory is created and has the configured version of SW installed
### A RX888 MkII enumerates as the bare Cypress FX3 bootloader (USB ID 04b4:00f3, product 'WestBridge') until firmware has been
### loaded into it, after which it re-enumerates as 04b4:00f1 'RX888mk2', the only form radiod will open.
### Since ka9q-radio 2026.04 radiod no longer loads that firmware itself.  Instead 'make install' puts in place the udev rule
### 70-rx888-boot.rules which starts rx888_boot.service (=> /usr/local/sbin/rx888_boot ${FIRMWARE from /etc/radio/rx888_bootfile.conf})
### when a 00f3 device is *added* to the USB bus.
### On a greenfield install the RX888 was plugged in and enumerated when the server booted, long before 'make install' installed that
### rule, so udev never sees an 'add' event for it.  The RX888 then sits in bootloader mode until it is power cycled while radiod
### restarts every 5 seconds with 'rx888_usb_init() failed' (seen at N8UR, RAC 175, on 2026-09-03).
### The plain 'sudo udevadm trigger' which WD has always run doesn't help: it synthesizes 'change' events and the rule matches only 'add'.
declare RX888_USB_VENDOR_ID="04b4"
declare RX888_UNPROGRAMMED_PRODUCT_ID="00f3"      ### The bare FX3 bootloader
declare RX888_PROGRAMMED_PRODUCT_ID="00f1"        ### After firmware has been loaded into the FX3
declare RX888_BOOT_TIMEOUT_SECS=30                ### Loading the firmware and re-enumerating normally takes about 2 seconds

function wd_boot_unprogrammed_rx888s() {
    local unprogrammed_count=$( lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} 2>/dev/null | wc -l )
    if (( unprogrammed_count == 0 )); then
        wd_logger 2 "There are no RX888s in FX3 bootloader mode on the USB bus"
        return 0
    fi
    if [[ ! -f ${KA9Q_RADIO_ROOT_DIR}/rules/70-rx888-boot.rules ]]; then
        ### ka9q-radio older than 2026-04-23 (e.g. a KA9Q_RADIO_COMMIT pin to d39fea8e in wsprdaemon.conf) has no rx888_boot:
        ### its radiod loads the firmware when it opens the RX888, so a bootloader-mode RX888 is expected here and not an error
        ### (G3ZIL's HPI5, 2026-11-19: WD stopped here with 'rx888_boot: command not found')
        wd_logger 2 "Found ${unprogrammed_count} RX888(s) in FX3 bootloader mode, but this ka9q-radio's radiod loads the firmware itself when it starts"
        return 0
    fi
    wd_logger 1 "Found ${unprogrammed_count} RX888(s) still in FX3 bootloader mode (USB ID ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID}), so replay the udev 'add' event which starts rx888_boot.service"
    sudo udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=${RX888_USB_VENDOR_ID} --attr-match=idProduct=${RX888_UNPROGRAMMED_PRODUCT_ID}
    local rc=$?
    if (( rc )); then
        wd_logger 1 "ERROR: 'sudo udevadm trigger --action=add ... --attr-match=idProduct=${RX888_UNPROGRAMMED_PRODUCT_ID}' => ${rc}"
        return ${rc}
    fi
    local timeout=0
    while (( timeout < RX888_BOOT_TIMEOUT_SECS )) && lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; do
        sleep 1
        (( ++timeout ))
    done
    if lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; then
        ### The udev rule didn't get it done (e.g. rx888_boot.service or ${KA9Q_RADIOD_CONF_DIR}/rx888_bootfile.conf is missing), so run the loader ourselves
        wd_logger 1 "After ${timeout} seconds a RX888 is still in FX3 bootloader mode. rx888_boot.service reported:\n$(sudo journalctl -u rx888_boot.service --no-pager -n 5 2>/dev/null)\nSo run the firmware loader directly"
        if [[ ! -x /usr/local/sbin/rx888_boot ]]; then
            wd_logger 1 "ERROR: the firmware loader /usr/local/sbin/rx888_boot is not installed, so 'sudo make install' in ~/wsprdaemon/ka9q-radio didn't complete. Run it by hand and check its output"
            return 1
        fi
        local firmware_file=$( sed -n 's/^FIRMWARE=//p' ${KA9Q_RADIOD_CONF_DIR}/rx888_bootfile.conf 2>/dev/null )
        sudo /usr/local/sbin/rx888_boot ${firmware_file}
        rc=$?
        if (( rc )); then
            wd_logger 1 "ERROR: 'sudo /usr/local/sbin/rx888_boot ${firmware_file}' => ${rc}"
            return ${rc}
        fi
        timeout=0
        while (( timeout < RX888_BOOT_TIMEOUT_SECS )) && lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; do
            sleep 1
            (( ++timeout ))
        done
        if lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; then
            ### Last resort: power cycle the port(s) the stuck device(s) sit on, if the hub can (wd-usb-power.sh)
            if wd_usb_power_recover_bootloader_stuck ; then
                wd_logger 1 "WARNING: a power cycle of its hub port got the bootloader-mode RX888 to load its firmware"
            else
                wd_logger 1 "ERROR: a RX888 is still in FX3 bootloader mode after running rx888_boot directly (and a power cycle of its port, if its hub allows one)"
                return 1
            fi
        fi
    fi
    local programmed_count=$( lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_PROGRAMMED_PRODUCT_ID} 2>/dev/null | wc -l )
    wd_logger 1 "Firmware was loaded and there are now ${programmed_count} programmed RX888(s) on the USB bus which radiod can open"
    return 0
}

### Apply WD's patches (ka9q-radio-patches/*.patch) to the pinned ka9q-radio checkout before it is built.
### Idempotent: a patch that is already in (reverse-applies cleanly) is skipped; one that no longer applies
### is reported and skipped, so an upstream fix or a pin change never breaks the build.  pull_commit()'s
### 'git restore/reset' undoes them, which is fine: they are re-applied at the next build.
function wd_apply_ka9q_radio_patches() {
    local dir=$1
    local patch name
    for patch in "${WSPRDAEMON_ROOT_DIR}"/ka9q-radio-patches/*.patch; do
        [[ -f ${patch} ]] || continue
        name=${patch##*/}
        if git -C "${dir}" apply --check --reverse "${patch}" > /dev/null 2>&1; then
            wd_logger 2 "${name} is already applied to ${dir}"
        elif git -C "${dir}" apply --check "${patch}" > /dev/null 2>&1; then
            if git -C "${dir}" apply "${patch}" > /dev/null 2>&1; then
                wd_logger 2 "Applied ${name} to ${dir}"
            else
                wd_logger 1 "ERROR: 'git apply ${name}' failed in ${dir}"
            fi
        else
            wd_logger 1 "WARNING: ${name} does not apply to ka9q-radio $(git -C "${dir}" rev-parse --short HEAD 2>/dev/null); building without it"
        fi
    done
    return 0
}

### Install the reference wisdom for this host's FFTW build string and CPU model, if we ship one.
###
### Planning locally is a bad deal on a receiver: fftw-wisdom defaults to FFTW_PATIENT, which CHOOSES
### between candidate plans by timing them, and every one of those timings on a live WD host is taken
### while radiod's fft thread owns a core and the decoders burst across the rest.  Measured on an idle
### n6gn5, pinned to radiod's own core inside its CAT partition, a full plan of the list below takes
### 1:47:51 of a 3.0 GHz core -- which is also why no site should be doing this at every start.
###
### The reference goes in as the SYSTEM wisdom and the site's own file is left alone.  radiod imports
### /etc/fftw/wisdomf and then /var/lib/ka9q-radio/wisdom, and FFTW accumulates both, so nothing a site
### has already measured is lost and the reference only fills in what it lacks.  That matters: across
### 50 fleet wisdom files collected 2026-09-15, EVERY one was missing between 32 and 155 of the
### reference's 155 entries, including files three times its size.  Bigger is not a superset.
###
### Returns 0 only when a reference was found and installed.  Anything else -- no radiod to ask, a
### build string or CPU we do not ship, an unreadable file -- returns non-zero so the caller falls back
### to planning locally in the background.
function wd_fftw_install_reference_wisdom()
{
    local wisdom_spec_list=$1 wisdom_marker_file_path=$2

    local build_string
    build_string=$( wd_fftw_build_string )
    if [[ -z ${build_string} ]]; then
        wd_logger 2 "Could not read radiod's FFTW build string, so no reference wisdom can be chosen"
        return 1
    fi
    ### The plan is chosen for a particular core and cache, so the reference is per CPU model as well as
    ### per codelet set.  lscpu's model name, lowercased, every run of non-alphanumerics collapsed to '-'.
    local cpu_slug
    cpu_slug=$( lscpu 2>/dev/null | grep -m1 "Model name" | sed 's/.*: *//; s/ *$//' | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]\+/-/g; s/^-//; s/-$//' )
    if [[ -z ${cpu_slug} ]]; then
        wd_logger 2 "Could not read this host's CPU model, so no reference wisdom can be chosen"
        return 1
    fi
    local reference_file="${FFTW_REFERENCE_WISDOM_DIR}/${build_string}/${cpu_slug}.wisdom"
    if [[ ! -r ${reference_file} ]]; then
        wd_logger 1 "WD ships no reference wisdom for ${build_string} on '${cpu_slug}', so this host has to measure its own FFT plan"
        return 1
    fi
    ### Refuse a reference that is not what it claims
    if ! head -1 "${reference_file}" | grep -q "fftwf_wisdom" ; then
        wd_logger 1 "ERROR: ${reference_file} does not look like fftwf wisdom, so it was not installed"
        return 1
    fi
    if cmp -s "${reference_file}" "${FFTW_SYSTEM_WISDOM_FILE_PATH}" ; then
        wd_logger 2 "${FFTW_SYSTEM_WISDOM_FILE_PATH} is already the ${cpu_slug} reference"
        return 1        ### nothing to do here, and the caller still has to establish coverage
    fi

    wd_logger 1 "Installing the ${cpu_slug} reference wisdom for ${build_string} as ${FFTW_SYSTEM_WISDOM_FILE_PATH}; ${KA9Q_RADIO_WISDOM_FILE_PATH} is left as this site measured it"
    sudo mkdir -p ${FFTW_SYSTEM_WISDOM_FILE_PATH%/*}
    sudo cp -p "${reference_file}" ${FFTW_SYSTEM_WISDOM_FILE_PATH}
    sudo chmod 664 ${FFTW_SYSTEM_WISDOM_FILE_PATH}
    sudo chown --reference=${FFTW_SYSTEM_WISDOM_FILE_PATH%/*} ${FFTW_SYSTEM_WISDOM_FILE_PATH}

    ### Record what it covers so no later start re-plans it
    echo "${wisdom_spec_list}" | sudo tee ${wisdom_marker_file_path} > /dev/null
    sudo chmod 664 ${wisdom_marker_file_path}
    wd_logger 1 "RESTART REQUIRED: radiod imports wisdom only at startup, so restart it to pick up the reference plan"
    return 0
}

### Report the FFTW build string radiod uses on this host, e.g. "fftw-3.3.10-sse2-avx".
### FFTW wisdom is keyed to the CODELET SET, not to the CPU model -- which is why n6gn3's file
### loaded and worked on n6gn5, a different part.  radiod prints the string at every start, and
### that is the only place it is stated exactly as FFTW itself computed it, so read it from the
### journal rather than trying to derive it from the installed library and the CPU flags.
### With sudo: a WD user outside the 'adm' and 'systemd-journal' groups sees no radiod lines at all and no error, so this
### returned nothing and no host like that was ever given its reference (KX4AZ-T, a 5825U with the 5825U reference shipped,
### ran on its own 531-plan file instead of the reference's 1,007).  Newest first (-r): the build string changes with the OS's
### FFTW package, and the OLDEST line in a long journal would name the build from before an upgrade.
function wd_fftw_build_string()
{
    local unit
    unit=$( systemctl list-units 'radiod@*' --no-legend 2>/dev/null | awk '{print $1}' | head -1 )
    [[ -n ${unit} ]] || return 1
    local line
    line=$( sudo journalctl -u "${unit}" -r --no-pager 2>/dev/null | grep -m1 "FFTW version:" )
    [[ -n ${line} ]] || return 1
    echo "${line##*FFTW version: }"
    return 0
}

function build_ka9q_radio() {
    local project_subdir=$1
    local project_logfile="${project_subdir}_build.log"

    wd_logger 2 "Starting"
    if [[ ! -e ${project_subdir} ]]; then
        wd_logger 1 "ERROR:  project_subdir=${project_subdir} doesn't exist"
        return 1
    fi
    local rc
    [[ ${project_subdir} == "ka9q-radio" ]] && wd_apply_ka9q_radio_patches "${project_subdir}"     ### before the timestamp snapshot, so a newly applied patch triggers a rebuild + install
    find ${project_subdir}  -type f -exec stat -c "%Y %n" {} \; | sort -n > before_make.txt
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'find ${project_subdir}  -type... > before_make.txt' => ${rc}"
        return 2
    fi
    wd_logger 2 "Building ${project_subdir}"
    local makefile_name="Makefile"
    local -a make_args=()
    if [[ ${project_subdir} == "ka9q-radio" ]]; then
        if [[ -f "${project_subdir}/Makefile.linux" ]]; then
            makefile_name="Makefile.linux"
        fi
        ### ka9q-radio's Makefile defaults every SDR driver to ENABLE_*=1, but these four need dev
        ### libraries WD does not install (libbladeRF.h, fobos.h, libhydrasdr/hydrasdr.h, SoapySDR/Device.h),
        ### so the build would fail.  ENABLE_SOAPY joined that list in 2026.09.09-1: the new soapy.c driver is
        ### on by default and needs libsoapysdr-dev.  WD drives no SoapySDR hardware, so disable it rather than
        ### add an apt dependency to every site.  Disable them; the radios WD supports (RX888, RTL-SDR, Airspy,
        ### AirspyHF, HackRF, Funcube) still build unchanged.  Override via KA9Q_RADIO_DISABLE_MAKE_ARGS if needed.
        local ka9q_radio_disable_make_args="${KA9Q_RADIO_DISABLE_MAKE_ARGS-ENABLE_BLADERF=0 ENABLE_FOBOS=0 ENABLE_HYDRASDR=0 ENABLE_SOAPY=0}"
        make_args+=( ${ka9q_radio_disable_make_args} )
    fi
    ( cd  ${project_subdir} ; make -f ${makefile_name} "${make_args[@]}" ) >&  ${project_logfile}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: compile of '${project_subdir}' returned ${rc}:\n$(< ${project_logfile})"
        return 3
    fi

    find ${project_subdir} -type f -exec stat -c "%Y %n" {} \; | sort -n > after_make.txt
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'find ${project_subdir}  -type...' > after_make.tx  => ${rc} "
        return 3
    fi
    diff before_make.txt after_make.txt > diff.log
    rc=$?
    local need_install="no"
    local install_failed_marker="${project_subdir}.make_install_failed"
    case ${rc} in
        0)
            wd_logger 2 "No new files were created by 'make'"
            ;;
        1)
            need_install="yes"
            ;;
        *)
            wd_logger 1 "ERROR: 'diff before_make.txt after_make.txt' => ${rc}:\n$(< diff.log)"
            exit 1
    esac
    if [[ ${need_install} == "no" && -f ${install_failed_marker} ]]; then
        wd_logger 1 "The last 'sudo make install' of '${project_subdir}' failed, so run it again"
        need_install="yes"
    fi
    if [[ ${need_install} == "no" && ${project_subdir} == "ka9q-radio" ]]; then
        ### 'make' built nothing new, but a previous 'sudo make install' may have failed or been interrupted after the build
        ### finished (G3ZIL's HPI5, 2026-11-19: no /usr/local/sbin/rx888_boot, so the RX888 stayed in FX3 bootloader mode).
        ### Every later run then skipped the install forever.  So also install whenever a program we depend on is missing.
        local -a installed_progs=( /usr/local/sbin/radiod )
        ### Only ka9q-radio from 2026-04-23 on (it has rules/70-rx888-boot.rules) installs rx888_boot.  Older code, e.g.
        ### d39fea8e which G3ZIL pins with KA9Q_RADIO_COMMIT, has rx888_boot.c but never installs it: its radiod loads
        ### the firmware itself.  Expecting it there would re-run 'make install' on every WD start.
        [[ -f ${project_subdir}/rules/70-rx888-boot.rules && " ${make_args[*]} " != *" ENABLE_RX888=0 "* ]] && installed_progs+=( /usr/local/sbin/rx888_boot )
        local prog
        for prog in "${installed_progs[@]}"; do
            if [[ ! -x ${prog} ]]; then
                wd_logger 1 "'make' built nothing new, but ${prog} is not installed, so run 'sudo make install'"
                need_install="yes"
                break
            fi
        done
    fi
    if [[ ${need_install} == "yes" ]]; then
        ( cd  ${project_subdir}; sudo make -f ${makefile_name} "${make_args[@]}" install ) >& ${project_logfile}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'sudo make install' of '${project_subdir}' returned ${rc}:\n$(tail -n 30 ${project_logfile})"
            touch ${install_failed_marker}      ### so the next run retries the install even if 'make' then has nothing to build
            return 4
        fi
        rm -f ${install_failed_marker}
    fi

    shopt -s nullglob
    local -a conf_files=( /etc/radio/radiod@*.conf )
    local -a conf_dirs=( /etc/radio/radiod@*.conf.d/ )
    shopt -u nullglob

    if (( ${#conf_files[@]} + ${#conf_dirs[@]} == 0 )); then
        wd_logger 1 "There are no radiod config files or directories in /etc/radio/, so we need to configure and start radiod"
    fi
    if (( ${#conf_files[@]} + ${#conf_dirs[@]} > 1 )); then
        wd_logger 1 "WARNING: There are multiple radiod configs: ${conf_files[*]} ${conf_dirs[*]}.  For now such configurations must be manually managed"
    fi

    ### We are configured to decode from a local RX888.  
    if ! getent group "radio" > /dev/null 2>&1; then
        wd_logger 1 "ERROR: the group 'radio' which should have been created by KA9Q-radio doesn't exist"
        exit 1
    fi
    if [[ ! -d ${KA9Q_RADIOD_CONF_DIR} ]]; then
        ### On a greenfield install the radiod conf dir may not yet exist, so create it owned by group 'radio'
        ### with the setgid bit and group write permission so members of 'radio' can install conf files there.
        wd_logger 1 "The KA9Q-radio config dir '${KA9Q_RADIOD_CONF_DIR}' doesn't exist, so create it owned by group 'radio'"
        sudo mkdir -p "${KA9Q_RADIOD_CONF_DIR}" && sudo chgrp radio "${KA9Q_RADIOD_CONF_DIR}" && sudo chmod 2775 "${KA9Q_RADIOD_CONF_DIR}"
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: failed to create '${KA9Q_RADIOD_CONF_DIR}' => ${rc}"
            exit 1
        fi
    fi
    if id -nG "${USER}" | grep -qw "radio" ; then
        if ! touch ${KA9Q_RADIOD_CONF_DIR}/test_writing 2> /dev/null ; then
            wd_logger 1 "You are a member of the group 'radio', but you need to log out of Linux and log in again in order to install KA9Q-radio files"
            exit 1
        fi
        rm ${KA9Q_RADIOD_CONF_DIR}/test_writing
        wd_logger 2 "'${USER}' is a member of the group 'radio', so we can proceed to create and/or create the radiod@conf file needed to run radios"
    else
        sudo usermod -aG radio ${USER}
        wd_logger 1 "NOTE: Needed to add user '${USER}' to the group 'radio', so YOU NEED TO logout/login to this server before KA9Q services can run"
        exit 1
    fi
 
    if [[ ! -d ${KA9Q_RADIOD_CONF_DIR} ]]; then
        wd_logger 1 "ERROR: can't find expected KA9Q-radio configuration directory '${KA9Q_RADIOD_CONF_DIR}'"
        exit 1
    fi
 
    ### Setup the radiod@conf files before starting or restarting it
    local ka9q_conf_name
    get_config_file_variable  "ka9q_conf_name" "KA9Q_CONF_NAME"
    if [[ -n "${ka9q_conf_name}" ]]; then
        wd_logger 2 "KA9Q radiod is using configuration '${ka9q_conf_name}' found in the WD.conf file"
    else
        ka9q_conf_name="${KA9Q_DEFAULT_CONF_NAME}"
        wd_logger 2 "KA9Q radiod is using the default configuration '${ka9q_conf_name}'"
    fi

    local radio_restart_needed="no"
    local ka9q_conf_dir="${KA9Q_RADIOD_CONF_DIR}"
    local ka9q_conf_file_name="radiod@${ka9q_conf_name}.conf"

    ### Default is to find the config sections in the old style single ..conf file
    local ka9q_conf_file_path="${KA9Q_RADIOD_CONF_DIR}/${ka9q_conf_file_name}"

    ### Standard check: remove the obsolete CHU frequencies from EVERY radiod conf on this host before (re)starting radiod.
    ### A multi-RX888 site runs one radiod per receiver (radiod@dipole.conf, radiod@ns-bev.conf, ...).  Only the conf named
    ### by KA9Q_CONF_NAME used to be reconciled, so every OTHER receiver silently kept its CHU channels forever -- and those
    ### are wideband IQ channels, so they are the expensive ones to leave running.
    local reconcile_conf reconcile_instance
    for reconcile_conf in ${KA9Q_RADIOD_CONF_DIR}/radiod@*.conf ; do
        [[ -f ${reconcile_conf} ]] || continue         ### no match, or a conf.d directory
        wd_reconcile_radiod_band_list "${reconcile_conf}"
        if (( $? != 1 )); then
            continue                                   ### 0 = already current, 2 = error (already logged)
        fi
        reconcile_instance=${reconcile_conf##*/radiod@}
        reconcile_instance=${reconcile_instance%.conf}
        if [[ ${reconcile_instance} == "${ka9q_conf_name}" ]]; then
            radio_restart_needed="yes"                 ### this instance is (re)started at the end of this function
        elif sudo systemctl is-active --quiet "radiod@${reconcile_instance}" ; then
            wd_logger 1 "Restarting radiod@${reconcile_instance} so it picks up its reconciled band list"
            sudo systemctl restart "radiod@${reconcile_instance}"
        else
            ### Do not START an instance the site has chosen not to run; just leave the cleaned conf for next time
            wd_logger 1 "Reconciled ${reconcile_conf}, but radiod@${reconcile_instance} is not running so it was left stopped"
        fi
    done

    ### Standard check: remove obsolete CHU entries from WSPR_SCHEDULE.  WD re-sources WD.conf every cycle.
    wd_reconcile_wspr_schedule "${WSPRDAEMON_CONFIG_FILE}"

    local rx888_rf_gain="#"
    if [[ -n "${RX888_RF_AGC_FIXED_GAIN-}" ]]; then
        wd_logger 1 "We are configured to set the RX888's RF AGC to the fixed value '${RX888_RF_AGC_FIXED_GAIN}'"
        rx888_rf_gain=${RX888_RF_AGC_FIXED_GAIN}   ## This must be a signed INT and shoud be in the range of -5 to 34"
    fi

    ### Which front end this radiod drives.  A conf that does not exist yet is about to be created from the RX888 template,
    ### and a conf naming no hardware is treated as the RX888 WD always assumed, so both keep the old behaviour.
    local radiod_hardware
    radiod_hardware=$( wd_radiod_hardware_type "${ka9q_conf_file_path}" )
    local radiod_is_rx888="yes"
    if [[ -n ${radiod_hardware} && ${radiod_hardware} != "rx888" ]]; then
        radiod_is_rx888="no"
        wd_logger 1 "radiod@${ka9q_conf_name} drives a '${radiod_hardware}', not an RX888, so WD leaves its hardware section, sample rate and RF gain as the site set them"
    fi

    ### INI/CONF FILE        SECTION   VARIABLE  DESIRED VALUE
    local init_file_section_variable_value_list=(
            "${ka9q_conf_file_path}  WSPR    agc          0"
            "${ka9q_conf_file_path}  WSPR    gain         0"
            "${ka9q_conf_file_path}  WSPR    low       1300"
            "${ka9q_conf_file_path}  WSPR    high      1700"
            "${ka9q_conf_file_path}  WSPR    encoding float"
        )
    if [[ ${radiod_is_rx888} == "yes" ]]; then
        init_file_section_variable_value_list+=(
            "${ka9q_conf_file_path}  rx888   gain       ${rx888_rf_gain}"    ### Default is to remark out any active gain = <INTEGER> lines so that RF AGC will be enabled, but that can be overridden
            "${ka9q_conf_file_path}  rx888   description 63"    ### avahi DNS names can be at most 63 characters and can't include '/' and other special chars, so error out if that isn't the case
        )
    fi

    ### [WWV-IQ]: WD used to force 'disable = no' on every start and every 'wds', so a site that turned off WWV IQ
    ### recording found it back on minutes later (KD2OM, 2026-12-04).  Those wideband IQ channels are among the most
    ### expensive radiod runs.  Now WD turns the group on only when a WSPR_SCHEDULE job records its stream, and otherwise
    ### leaves 'disable' as the site set it.  A conf with no [WWV-IQ] section at all is left alone unless a job needs it.
    local wwv_conf_text wwv_stream
    wwv_conf_text=$( wd_radiod_conf_text "${ka9q_conf_file_path}" )
    [[ -z ${wwv_conf_text} && -f ${KA9Q_TEMPLATE_FILE} ]] && wwv_conf_text=$( cat "${KA9Q_TEMPLATE_FILE}" )   ### about to be created from it
    if grep -qiE '^[[:space:]]*\[.*WWV-IQ\][[:space:]]*$' <<< "${wwv_conf_text}"; then
        wwv_stream=$( wd_radiod_conf_value WWV-IQ data <<< "${wwv_conf_text}" )
        init_file_section_variable_value_list+=(
            "${ka9q_conf_file_path}  WWV-IQ  agc          0"
            "${ka9q_conf_file_path}  WWV-IQ  gain         0"
            "${ka9q_conf_file_path}  WWV-IQ  encoding float"
        )
        if wd_schedule_uses_stream "${wwv_stream:-wwv-iq.local}" ; then
            init_file_section_variable_value_list+=("${ka9q_conf_file_path}  WWV-IQ  disable     no")
        else
            wd_logger 2 "No WSPR_SCHEDULE job records ${wwv_stream:-wwv-iq.local}, so [WWV-IQ] 'disable' is left as the site set it"
        fi
    elif wd_schedule_uses_stream "wwv-iq.local" ; then
        wd_logger 1 "ERROR: WSPR_SCHEDULE records wwv-iq.local, but ${ka9q_conf_file_path} has no [WWV-IQ] section, so those jobs will get no data"
    fi

    ### [FT8] and [FT4]: for WSJT-X's jt9 (WD_FT_DECODER="jt9", wd_ft_jt9_ready()) as [WSPR]: 32-bit float, unscaled, no AGC.
    ### radiod's usb preset otherwise runs them 16-bit with its AGC on, hot (KJ6MKI: -17 dBFS, its gain moving up to 20 dB in
    ### seconds on 40, 17 and 10 m), and at KJ6MKI on 2026-10-18 that cost ~1% of the FT8 decodes and read SNRs ~1 dB low.
    ### decode_ft8 reads 16-bit files only, so for it the three lines are remarked out, back to the preset's defaults.  Only a
    ### conf with those sections: a site whose FT channels are elsewhere, or that has none, is left alone.
    local ft_section ft_value ft_variable ft_jt9=no
    wd_ft_jt9_ready && ft_jt9=yes
    local -a ft_conf_files=( ${ka9q_conf_file_path} )
    [[ -d ${ka9q_conf_file_path}.d ]] && ft_conf_files=( $(find ${ka9q_conf_file_path}.d -type f ! -name '*~') )
    for ft_section in FT8 FT4; do
        grep -qiE "^[[:space:]]*\[.*${ft_section}\][[:space:]]*$" ${ft_conf_files[@]} 2> /dev/null || continue
        for ft_variable in encoding agc gain; do
            if [[ ${ft_jt9} == yes ]]; then
                case ${ft_variable} in encoding) ft_value=float ;; *) ft_value=0 ;; esac
            else
                ft_value="#"
            fi
            init_file_section_variable_value_list+=("${ka9q_conf_file_path}  ${ft_section}  ${ft_variable}  ${ft_value}")
        done
    done

    ### Case-INSENSITIVE, and "starts with y", matching how KA9Q_RUNS_ONLY_REMOTELY is normalised below.
    ### ON5KQ had RX888_64_MSPS="YES" and both his RX888s at 64.8 Msps.  The old test compared against a
    ### lower-case "yes", so "YES" failed it and WD would have rewritten his conf to 129600000 the moment it
    ### managed that radiod -- taking fft from 0.54 to 2.75 Gcycle/s on a box whose owner had just shut it
    ### down for running over 70 C.  A config value's capitalisation must never decide that.
    if [[ ${radiod_is_rx888} != "yes" ]]; then
        :                                          ### not an RX888: its sample rate is the site's to choose
    elif [[ "${RX888_64_MSPS:-no}" =~ ^[Yy] ]]; then
        init_file_section_variable_value_list+=("${ka9q_conf_file_path}  rx888   samprate     64800000")
    else
        ### The default is to run the RX888 at 129.6 Msps
        init_file_section_variable_value_list+=("${ka9q_conf_file_path}  rx888   samprate    129600000")
    fi

    ### [global] fft-threads: RADIOD_FFT_THREADS from wsprdaemon.conf if set; else 2 at 129.6 Msps on a CPU in
    ### WD_SLOW_FFT_CPU_MODELS (radiod-pin-threads.sh puts the two on different cores); else radiod's own setting stays.
    local radiod_fft_threads=${RADIOD_FFT_THREADS-}
    if [[ -z ${radiod_fft_threads} && ${radiod_is_rx888} == "yes" && ! "${RX888_64_MSPS:-no}" =~ ^[Yy] ]] && wd_cpu_model_in "${WD_SLOW_FFT_CPU_MODELS}"; then
        radiod_fft_threads=2
    fi
    if [[ -n ${radiod_fft_threads} ]]; then
        init_file_section_variable_value_list+=("${ka9q_conf_file_path}  global  fft-threads  ${radiod_fft_threads}")
    fi

    if ! [[ -d ${ka9q_conf_file_path}.d ]]; then
        wd_logger 2 "Checking KA9Q configurations in files in old style single file ${ka9q_conf_file_path}"

        if [[ ! -f ${ka9q_conf_file_path} ]]; then
            if ! [[ -f ${KA9Q_TEMPLATE_FILE} ]]; then
                wd_logger 1 "ERROR: the conf file '${ka9q_conf_file_path}' for configuration ${ka9q_conf_name} does not exist"
                echo ${force-abort}
            else
                wd_logger 1 "Creating ${ka9q_conf_file_path} from template ${KA9Q_TEMPLATE_FILE}"
                cp ${KA9Q_TEMPLATE_FILE} ${ka9q_conf_file_path}
                radio_restart_needed="yes"
            fi
        fi
        if grep -q "m[0-9]*k" ${ka9q_conf_file_path} ; then
            ### 3/12/25 - RR   The template radiod@rx888-wsprdaemon.conf included in Ka9q-radio installations to date includes an invalid 17m FT4 band frequency specification "18m10k000"
            ###           This section repairs that and any other similarly corrupted frequency specs
            wd_logger 1 "Fixing corrupt frequency value(s) '$(grep -oE "m[0-9]*k" ${ka9q_conf_file_path})' found in  ${ka9q_conf_file_path}"
            sed -i -E 's/(m[0-9]*)k/\1/g' ${ka9q_conf_file_path}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'sed -i -E 's/(m[0-9]*)k/\1/g' ${ka9q_conf_file_path}' => $rc, so failed to correct corrupt freq line(s)"
            else
                wd_logger 1 "Fixed correct corrupt freq line(s), so restart radiod"
                radio_restart_needed="yes"
            fi
        fi
    else
        ka9q_conf_dir="${ka9q_conf_file_path}.d"
        wd_logger 2 "Checking KA9Q configurations in files in new style directory ${ka9q_conf_dir}"
        if find ${ka9q_conf_dir} -mindepth 1 -type f -print -quit | grep -q .; then
            wd_logger 2 "There are flat files in ${ka9q_conf_dir}"
        else
            wd_logger 1 "${ka9q_conf_dir} exists, but there are no files in it"
            echo ${force_abort}
        fi
        local new_style_conf_file
        local index
        for (( index=0; index < ${#init_file_section_variable_value_list[@]}; ++index )); do
            local config_variable_info_list=( ${init_file_section_variable_value_list[index]} )
            local target_section=${config_variable_info_list[1]}
            local target_section_regex="^\[.*${target_section}\]"
            local target_section_file_path_list=( $(grep -il "${target_section_regex}" $( find ${ka9q_conf_dir} -type f ! -name '*~') ) )   ## Ignore Phil's editor's ...~ files
            if (( ${#target_section_file_path_list[@]} == 0 )); then
                wd_logger 1 "ERROR: can't find a file in ${ka9q_conf_dir} which contains [${target_section}]"
                echo ${force_abort}
            elif  (( ${#target_section_file_path_list[@]} > 1 )); then
                 wd_logger 1 "ERROR: found  ${#target_section_file_path_list[@]} which contain [${target_section}]: ${target_section_file_path_list[*]}"
                echo ${force_abort}
            else
                wd_logger 2 "Found regex of [${target_section}] in ${target_section_file_path_list[0]}"

                local section_config_file_path="${target_section_file_path_list[0]}"
                local old_entry="${config_variable_info_list[*]}"
                 config_variable_info_list[0]="${section_config_file_path}"
                 init_file_section_variable_value_list[index]="${config_variable_info_list[*]}"
                 wd_logger 2 "Changed file path in:\n'${old_entry}' to:\n'${init_file_section_variable_value_list[index]}'\n"
            fi
        done
    fi
    wd_logger 2 "Done setting up conf targets"

   local index
    for (( index=0; index < ${#init_file_section_variable_value_list[@]}; ++index )); do
        wd_logger 2 "Checking .conf/.ini file variable with: 'update_ini_file_section_variable ${init_file_section_variable_value_list[index]}'"
        update_ini_file_section_variable ${init_file_section_variable_value_list[index]}
        rc=$?
        case $rc in
            0)
                wd_logger 2 "Made no changes"
                ;;
            1)
                wd_logger 1 "Made changes, so radiod restart is needed"
                radio_restart_needed="yes"
                  ;;
            *)
                 wd_logger 1 "ERROR: 'update_ini_file_section_variable ${init_file_section_variable_value_list[index]}' => $rc"
                 exit 1
                 ;;
         esac
    done

    ### Make sure the wisdom radiod needs exists -- WITHOUT holding up this start while it is computed
    ###
    ### rof3240000 is the forward transform radiod runs at 129.6 Msps, and it is the one that takes hours to plan.
    ### A 64.8 Msps site runs rof1620000 instead and should not pay for the big one.
    local fft_129_Msps=""
    if [[ ${radiod_is_rx888} == "yes" && ! "${RX888_64_MSPS:-no}" =~ ^[Yy] ]]; then      ### same case-insensitive test; "YES" here cost hours of needless wisdom computation.  Only an RX888 runs it at all
        fft_129_Msps="rof3240000"
    fi
    local wisdom_spec_list="cif55 cif100 cif175 cif220 cif300 cif350 cif400 cif420 cif512 cif600 cif825 cif1650 cif2048 cif2080 cif2400 cif3250 cif4095 cif4875 cif8125 cob15 cob45 cob55 cob85 cob100 cob160 cob175 cob200 cob205 cob220 cob300 cob320 cob350 cob400 cob405 cob420 cob480 cob512 cob600 cob800 cob810 cob825 cob960 cob1200 cob1600 cob1620 cob1650 cob1920 cob2048 cob2080 cob2400 cob3200 cob3240 cob3250 cob4095 cob4800 cob4860 cob4875 cob6930 cob8100 cob8125 cob9600 cob16200 cob32400 cob40500 cob81000 cob162000 cof512 cof1625 cof1638 cof1650 cof1664 cof1680 cof1750 cof1760 cof2000 cof2048 cof2200 rof3240 rof6480 rof8100 rof12960 rof16200 rof25920 rof32400 rof64800 rof129600 rof162000 rof259200 rof324000 rof1620000"
    [[ -n "${fft_129_Msps}" ]] && wisdom_spec_list="${fft_129_Msps} ${wisdom_spec_list}"
    ### NOT under /tmp.  These hosts run fs.protected_regular=2, which forbids an O_CREAT open of an
    ### existing regular file in a sticky world-writable directory unless the caller owns the file or the
    ### directory owner does.  /tmp is root:root 1777, and older WD ran fftwf-wisdom in the foreground as
    ### the wsprdaemon user, so it left a wsprdaemon-owned /tmp/wisdom behind.  The planner now runs as a
    ### root systemd unit, and root is refused that file just like anyone else -- so the plan died in
    ### milliseconds with
    ###     fftw-wisdom: error creating "/tmp/wisdom" Permission denied
    ### on every WD start, for ever, while WD cheerfully announced it was "running in the background".
    ### G4ZFQ reported the message on 2026-09-18; a sweep that day found 27 of 59 RAC hosts with a
    ### /tmp/wisdom root could not write, 8 of them frozen on the thin 154-plan wisdom, which is exactly
    ### the population the comment below describes as stuck at ~154 plans.  Writing where WD owns the
    ### directory removes the whole class, and also the "a leftover partial /tmp/wisdom is bigger, so it
    ### gets installed" hazard, since this path is now private to the run.
    local tmp_wisdom_file_path="${KA9Q_RADIO_WISDOM_FILE_PATH}.new"
    local wisdom_marker_file_path="${KA9Q_RADIO_WISDOM_FILE_PATH}.specs"
    local wisdom_runner_path="/usr/local/sbin/wd-fftw-wisdom.sh"
    local wisdom_log_file_path="/var/log/wd-fftw-wisdom.log"
    local wisdom_service_name="wd-fftw-wisdom"

    ### This used to run fftwf-wisdom in the foreground on every start, print "may take hours", tail its progress,
    ### and then decide whether to keep the result by comparing file SIZES.  Three things went wrong with that.
    ### An operator watching their receiver sit there for hours interrupts it.  On a greenfield install the existing
    ### file is 0 bytes, so a leftover partial /tmp/wisdom is "larger" and gets installed anyway.  And the exit
    ### status of fftwf-wisdom was never examined at all.
    ###
    ### What that leaves is a wisdom file holding the small transforms and no plan for the one transform radiod
    ### actually runs.  FFTW then falls back to an estimate plan and fft costs about twice what it should, with
    ### nothing in any log to say so: radiod still prints 'fftwf_import_wisdom_from_filename(...) succeeded',
    ### which only means the file parsed.  A 2026-09-14 sweep of the 35 RAC hosts running radiod found 11 stuck
    ### this way at ~154 plans against 400-600 where a run had finished; OE3GBB's /tmp/wisdom had been frozen at
    ### its thin 14,930 bytes since 2026-09-10 through several WD restarts.  n6gn5 measured fft at 99.8% of a
    ### 2.93 GHz core with 156 plans and 49.6% with 590, on identical 129.6 Msps work.
    ###
    ### So the planning now runs detached, as a nice 19 transient systemd unit OUTSIDE WD's cgroup, and installs
    ### its own result.  WD does not wait for it, a WD restart in the middle of a multi-hour plan does not kill it,
    ### and nothing is installed unless the run finished.  The specs it covered are recorded beside the wisdom so
    ### a healthy site never plans again -- which is what made operators interrupt it in the first place.
    ### Note there is deliberately no 'killall fftwf-wisdom' here any more: that is what would guarantee the
    ### background planner never reaches the end.
    if [[ -f ${KA9Q_RADIO_WISDOM_FILE_PATH} && -f ${FFTW_SYSTEM_WISDOM_FILE_PATH} && -f ${wisdom_marker_file_path} ]] \
        && [[ "$(cat ${wisdom_marker_file_path} 2>/dev/null)" == "${wisdom_spec_list}" ]]; then
        wd_logger 2 "${KA9Q_RADIO_WISDOM_FILE_PATH} already covers '${wisdom_spec_list}', so there is no FFT planning to do"
    elif wd_fftw_install_reference_wisdom "${wisdom_spec_list}" "${wisdom_marker_file_path}" ; then
        wd_logger 1 "Installed reference wisdom, so radiod has a measured FFT plan without this host computing one"
    elif systemctl is-active --quiet ${wisdom_service_name}.service 2>/dev/null ; then
        wd_logger 1 "The FFT planning radiod needs is still running in the background as ${wisdom_service_name}.service, started $(systemctl show ${wisdom_service_name}.service -p ActiveEnterTimestamp --value 2>/dev/null).  Watch it with 'journalctl -u ${wisdom_service_name} -f' or in ${wisdom_log_file_path}"
    else
        ### The runner installs the result itself, so that a WD restart part way through a multi-hour plan costs nothing
        sudo tee ${wisdom_runner_path} > /dev/null <<EOF
#!/bin/bash
### Written by WD's build_ka9q_radio().  Plans the FFTs radiod needs, then installs the result.
exec >> ${wisdom_log_file_path} 2>&1
echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) planning '${wisdom_spec_list}'"
declare ref_arg=""
[[ -f ${KA9Q_RADIO_WISDOM_FILE_PATH} ]] && ref_arg="-w ${KA9Q_RADIO_WISDOM_FILE_PATH}"
### Measure ON the core radiod's fft thread will run on.  fftwf-wisdom defaults to FFTW_PATIENT, which
### chooses between candidate plans by TIMING them, so a plan ranked on some other core -- at a different
### clock ceiling, outside the radiod L3/CAT partition -- is ranked for a core that will never run it.
### That is what wisdom/README.md means by measuring pinned, and this runner did not do it.
### It cannot land there by accident either: on a CPU-tuned host systemd's own affinity mask excludes the
### radiod cores, so every transient unit inherits a mask without them (at UCI-Silo PID 1 held
### 0,2-6,8-11, with CPU1 and CPU7 held out for radiod's fft and proc_rx888).  It has to ask, by name.
declare fft_cpu="" plan_out=""
declare -a pin_cmd=()
plan_out=\$( \${WD_CPU_PLAN:-/usr/local/sbin/wd-cpu-plan.sh} 2>/dev/null ) && eval "\${plan_out}"
[[ \${WD_PLAN_OK:-no} == "yes" ]] && fft_cpu=\${WD_RADIOD0_FFT_CPU:-}
if [[ -n \${fft_cpu} ]]; then
    pin_cmd=( taskset -c \${fft_cpu} )
    echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) pinning the planner to CPU\${fft_cpu}, the core radiod's fft thread runs on"
else
    echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) WARNING: the CPU plan names no fft core, so the planner is NOT pinned and its timings will rank plans for whatever core it happens to land on"
fi
### Anything left by an interrupted run is worthless, and removing it first means the open below is a
### create rather than a truncate of someone else's file
rm -f ${tmp_wisdom_file_path}
/usr/bin/time "\${pin_cmd[@]}" stdbuf -oL -eL fftwf-wisdom -v -T 1 \${ref_arg} -o ${tmp_wisdom_file_path} ${wisdom_spec_list}
declare rc=\$?
if (( rc )); then
    echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) ERROR: 'fftwf-wisdom' => \${rc}, so nothing was installed"
    exit \${rc}
fi
declare installed_all="yes" wisdom_file new_size cur_size
for wisdom_file in ${KA9Q_RADIO_WISDOM_FILE_PATH} ${FFTW_SYSTEM_WISDOM_FILE_PATH} ; do
    new_size=\$(stat -c %s ${tmp_wisdom_file_path} 2>/dev/null || echo 0)
    cur_size=0
    [[ -f \${wisdom_file} ]] && cur_size=\$(stat -c %s \${wisdom_file})
    if (( new_size < cur_size )); then
        ### A completed run starts from the existing file, so this should not happen; leave the better file alone
        echo "WARNING: the \${new_size} byte result is smaller than the \${cur_size} byte \${wisdom_file}, so \${wisdom_file} was left alone"
        installed_all="no"
    elif (( new_size > cur_size )); then
        ### On a greenfield install /etc/fftw doesn't exist (nothing in Debian/Ubuntu creates it), so the 'cp' below would fail
        mkdir -p \${wisdom_file%/*}
        cp -p ${tmp_wisdom_file_path} \${wisdom_file}
        chmod 664 \${wisdom_file}
        chown --reference=\${wisdom_file%/*} \${wisdom_file}
        echo "installed the \${new_size} byte result as \${wisdom_file}"
    fi
done
if [[ \${installed_all} == "yes" ]]; then
    ### Record what this wisdom covers so no later start re-plans it
    echo "${wisdom_spec_list}" > ${wisdom_marker_file_path}
    chmod 664 ${wisdom_marker_file_path}
    echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) done"
fi
EOF
        sudo chmod 755 ${wisdom_runner_path}
        if sudo systemd-run --unit=${wisdom_service_name} --description="WD FFT planning for radiod" --nice=19 --collect ${wisdom_runner_path} > /dev/null 2>&1 ; then
            wd_logger 1 "The FFT planning radiod needs has not been done, so it is now running in the background as ${wisdom_service_name}.service at nice 19.  It can take hours, but WD is not waiting for it and neither should you; until it finishes radiod runs an estimated FFT costing about twice the CPU.  Watch it with 'journalctl -u ${wisdom_service_name} -f'"
        else
            wd_logger 1 "ERROR: 'systemd-run ${wisdom_service_name}' failed, so the FFT planning radiod needs has not been done.  Until it is, radiod's fft thread costs about twice the CPU it needs.  Run '${wisdom_runner_path}' by hand"
        fi
    fi

    ### Make sure the udev permissions are set to allow radiod access to the RX888 on the USB bus
    wd_logger 2 "Instructing the udev system to give radiod permissions to access the RX888"
    sudo udevadm control --reload-rules
    sudo udevadm trigger
    sudo chmod g+w ${KA9Q_RADIOD_LIB_DIR}

    ### On a greenfield install the RX888 has been sitting in FX3 bootloader mode since the server booted, so load its firmware now
    wd_boot_unprogrammed_rx888s
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'wd_boot_unprogrammed_rx888s' => ${rc}"
        exit 1
    fi

    local cpu_core_count=$( grep -c '^processor' /proc/cpuinfo )
    if [[ "${WD_CPU_TUNING-yes}" == "yes" ]]; then
        ### The layout is owned by wd-cpu-plan.sh, which writes per-instance drop-ins.  Writing
        ### CPUAffinity into the radiod@.service template as well would leave two sources of truth.
        wd_logger 2 "WD_CPU_TUNING=yes, so radiod cores come from wd-cpu-plan.sh; not setting CPUAffinity from RADIOD_CPU_CORES"
    elif [[ -z "${RADIOD_CPU_CORES-}" ]] && (( cpu_core_count < 6 )); then
        wd_logger 2 "Found only ${cpu_core_count} cores, so don't restrict which cores it can run on"
    else
        local radiod_cores
        if [[ -n "${RADIOD_CPU_CORES+set}" ]]; then
             radiod_cores="$RADIOD_CPU_CORES"
             wd_logger 1 "RADIOD_CPU_CORES='$RADIOD_CPU_CORES' in WD.conf, so configure radiod to run in those cores"
         else
             radiod_cores="$(< /sys/devices/system/cpu/cpu0/topology/thread_siblings_list )"
             wd_logger 2 "This CPU has ${cpu_core_count} cores, so restrict radiod to cores ${radiod_cores}"
        fi
        local radio_service_file_path="/etc/systemd/system/radiod@.service"
        update_ini_file_section_variable "$radio_service_file_path"  "Service" "CPUAffinity" "$radiod_cores"
        rc=$?
        case $rc in
            0)
                wd_logger 2 "Made no changes to ${radio_service_file_path}"
                ;;
            1)
                wd_logger 1 "Made changes to ${radio_service_file_path}, so 'sudo systemctl daemon-reload' and radiod restart is needed"
                sudo systemctl daemon-reload
                rc=$? ; if (( rc )); then
                    wd_logger 1 "'sudo systemctl daemon-reload' => $rc after change to  ${radio_service_file_path}"
                    echo ${force_abort}
                fi
                radio_restart_needed="yes"
                ;;
            *)
                wd_logger 1 "ERROR: 'update_ini_file_section_variable ${radio_service_file_path}' => $rc"
                exit 1
                ;;
        esac
    fi

    ### Only an RX888 site needs an RX888 on the bus.  This check used to run everywhere, so a host whose radiod drives an
    ### Airspy HF+ (or any other front end ka9q-radio supports) was told "can't find a RX888 MkII" and WD exited (KD2OM).
    if [[ ${radiod_is_rx888} != "yes" ]]; then
        wd_logger 2 "radiod@${ka9q_conf_name} drives a '${radiod_hardware}', so WD does not look for an RX888 on the USB bus"
    elif ! lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_PROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; then
        if lsusb -d ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID} > /dev/null 2>&1 ; then
            wd_logger 1 "KA9Q-radio software is installed and configured and a RX888 MkII is attached to a USB port, but it is still in FX3 bootloader mode (USB ID ${RX888_USB_VENDOR_ID}:${RX888_UNPROGRAMMED_PRODUCT_ID}), so radiod can't use it. Check 'sudo journalctl -u rx888_boot.service'"
        else
            wd_logger 1 "KA9Q-radio software is installed and configured, but can't find a RX888 MkII attached to a USB port!"
        fi
        exit 1
    else
        wd_logger 2 "Found a programmed RX888 MkII attached to a USB port."
    fi

    ### Every radiod this host must run: the KA9Q_CONF_NAME instance plus one per local RX888 that a RECEIVER_LIST stream comes from
    ### (wd_local_radiod_instances in wd-usb-power.sh).  Only the KA9Q_CONF_NAME one used to be started here, so at KX4AZ-T a 'wdz'
    ### then 'wda' brought back radiod@dipole and left both Beverage radiods down until the next reboot.
    local -a local_radiods=( $( wd_local_radiod_instances ) )
    [[ " ${local_radiods[*]} " == *" ${ka9q_conf_name} "* ]] || local_radiods=( "${ka9q_conf_name}" "${local_radiods[@]}" )
    local radiod_instance
    local -a radiod_restart_list=()
    if [[  ${radio_restart_needed} == "no" ]] ; then
        ### Nothing was rebuilt, so only START the radiods that are down.  Bouncing a healthy one costs it a decode cycle: when
        ### radiod@dipole's RX888 was unplugged at KX4AZ-T every wd command used to restart the healthy radiod@ns-bev too.
        for radiod_instance in "${local_radiods[@]}" ; do
            sudo systemctl is-active --quiet "radiod@${radiod_instance}" || radiod_restart_list+=( "${radiod_instance}" )
        done
        if (( ! ${#radiod_restart_list[@]} )); then
            wd_logger 2 "The installation and configuration checks found no changes were needed and all ${#local_radiods[@]} local radiods (${local_radiods[*]}) are running, so nothing more to do"
            return 0
        fi
        wd_logger 2 "The installation and configuration checks found no changes were needed, but radiod ${radiod_restart_list[*]} is not running, so start it"
    else
        wd_logger 1 "Installation and configuration checks made changes that require radiod to be started/restarted"
        ### A rebuild replaces /usr/local/sbin/radiod, but a running process keeps executing the OLD binary until it is restarted:
        ### at KX4AZ-T after an upgrade radiod@dipole had the new binary while radiod@ns-bev was still on the old one.  So restart
        ### every local radiod, plus any OTHER radiod@ that happens to be running.
        radiod_restart_list=( "${local_radiods[@]}" )
        local other_conf other_inst
        for other_conf in ${KA9Q_RADIOD_CONF_DIR}/radiod@*.conf ; do
            [[ -f ${other_conf} ]] || continue
            other_inst=${other_conf##*/radiod@}
            other_inst=${other_inst%.conf}
            [[ " ${radiod_restart_list[*]} " == *" ${other_inst} "* ]] && continue
            if sudo systemctl is-active --quiet "radiod@${other_inst}" ; then
                radiod_restart_list+=( "${other_inst}" )
            fi
        done
    fi
    wd_rx888_usb_report
    local restart_rc=0 refusal
    for radiod_instance in "${radiod_restart_list[@]}" ; do
        refusal=$( wd_local_radiod_refusal "${radiod_instance}" )
        if [[ -n ${refusal} ]]; then
            wd_logger 1 "ERROR: not starting radiod@${radiod_instance}: ${refusal}"
            continue
        fi
        ### A radiod whose conf names an RX888 serial that is not on the USB bus exits 66 at once; starting it anyway
        ### only produces a restart loop and blocks here.  Say what is missing and move on to the other radios.
        local _want="" _have _instance_hw _instance_is_rx888="yes"
        _instance_hw=$( wd_radiod_hardware_type "${KA9Q_RADIOD_CONF_DIR}/radiod@${radiod_instance}.conf" )
        [[ -n ${_instance_hw} && ${_instance_hw} != "rx888" ]] && _instance_is_rx888="no"
        ### The RX888 serial checks and USB recovery below are for RX888s only: an Airspy HF+ conf may carry its own
        ### 'serial =', which is not an RX888 serial and would never be found among them.
        [[ ${_instance_is_rx888} == "yes" ]] && _want=$( awk -F= '/^[[:space:]]*serial[[:space:]]*=/{v=$2; sub(/^[[:space:]]+/,"",v); sub(/[[:space:]#].*$/,"",v); print toupper(v); exit}' "${KA9Q_RADIOD_CONF_DIR}/radiod@${radiod_instance}.conf" 2>/dev/null )
        if [[ -n ${_want} && ${_want} != FILL_IN* ]]; then
            _have=$( wd_rx888_serials_present )
            if [[ " ${_have} " != *" ${_want} "* ]]; then
                ### Before giving up, pull its plug from software: if the radio sits on a hub port uhubctl can switch
                ### (or did when WD last saw it), a power cycle brings a hung RX888 back.  See wd-usb-power.sh
                if wd_usb_power_recover_rx888 "${_want}"; then
                    _have=$( wd_rx888_serials_present )
                fi
            fi
            if [[ " ${_have} " != *" ${_want} "* ]]; then
                wd_logger 1 "ERROR: radiod@${radiod_instance} wants RX888 serial ${_want}, which is NOT on the USB bus (programmed RX888s present: ${_have:-none}).  Plug it in / move it, then 'sudo systemctl restart radiod@${radiod_instance}'.  Not starting it now.  'wd -u' shows what WD knows about that radio's port"
                ### Deliberately not started is not a failed build: returning 1 here made install_github_project() report the
                ### build as failed and ka9q-services-setup() then tried to start the very same radiod anyway (KX4AZ-T)
                continue
            fi
        fi
        if timeout 60 sudo systemctl restart "radiod@${radiod_instance}" > /dev/null ; then
            wd_logger 2 "radiod@${radiod_instance} was started"
            ### Enabled, so that a reboot brings it back before WD starts and the watchdog (wd_usb_power_check) looks after it.  KX4AZ-T
            ### had radiod@dipole disabled and the two Beverage radiods enabled, so each one came back by a different path, or not at all.
            if [[ " ${local_radiods[*]} " == *" ${radiod_instance} "* ]] && ! systemctl is-enabled --quiet "radiod@${radiod_instance}" 2>/dev/null ; then
                sudo systemctl enable "radiod@${radiod_instance}" > /dev/null 2>&1 \
                    && wd_logger 1 "Enabled radiod@${radiod_instance}, one of this host's ${#local_radiods[@]} local radiods" \
                    || wd_logger 1 "ERROR: 'sudo systemctl enable radiod@${radiod_instance}' failed"
            fi
        else
            ### The RX888 is on the bus (checked above) but radiod still will not run.  The usual reason is the wedge
            ### described at the top of wd-usb-power.sh: the radio enumerates and answers control traffic but delivers no
            ### samples, so radiod exits with "No rx888 data" and aborts in libusb, which systemd reports here as a core
            ### dump.  Re-enumerating the device clears that; radiod's own libusb_reset_device() does not.  One attempt,
            ### throttled inside wd_usb_power_recover_wedged_rx888, before reporting the failure (N6GN3, 2026-09-14).
            if [[ ${_instance_is_rx888} == "yes" ]] && wd_usb_power_radiod_is_wedged "${radiod_instance}" \
                && wd_usb_power_recover_wedged_rx888 "${radiod_instance}" "${_want}" ; then
                wd_logger 1 "WARNING: radiod@${radiod_instance} would not start until WD re-enumerated its RX888${_want:+ ${_want}}; it is running now"
            else
                wd_logger 1 "ERROR: radiod@${radiod_instance} failed to start"
                restart_rc=1
            fi
        fi
    done
    return ${restart_rc}

}

#function test_get_conf_section_variable() {
#    get_conf_section_variable "test_value" /etc/radio/radiod@rx888-wsprdaemon.conf FT8 "data"
#}
#declare test_value
#test_get_conf_section_variable
#printf "%s\n" ${test_value}
#exit
declare KA9Q_FT_TMP_ROOT="${KA9Q_FT_TMP_ROOT-/var/lib/ka9q-radio}"             ### Configure the dameon with runspcmrecord to put its wav files here is subdirs under here

declare KA9Q_DECODE_FT_CMD="/usr/local/bin/decode_ft8"               ### hacked code which decodes both FT4 and FT8 
declare KA9Q_FT8_LIB_REPO_URL="https://github.com/ka9q/ft8_lib.git" ### Where to get that code
declare KA9Q_DECODE_FT8_DIR="${WSPRDAEMON_ROOT_DIR}/ft8_lib"        ### Like ka9q-radio, ka9q-web amd onion, build 'decode-ft' in a subdirectory of WD's home

### FT8 and FT4 decoding: WD_FT_DECODER="jt9" (the default) decodes each band with WSJT-X's decoders (ubersdr_wsprd's jt9,
### the one WD builds to decode FST4W), one long-running 'jt9 --feed' per band, in place of ka9q/ft8_lib's decode_ft8, and has radiod
### send the FT channels as it sends WSPR's: 32-bit float, unscaled, no AGC (see wd_ft_jt9_ready()).  See wd-ft-decode.sh: at KJ6MKI it decoded ~70% more FT8 messages and gave ~57% more
### PSKReporter spots, keeping WSJT-X's hash table so hashed calls resolve, for ~1.3 s of CPU a 15 s period a band at
### depth 2 (decode_ft8: 48 ms; WD_FT_FAST cuts jt9's by ~40%).  ON5KQ ran it 24 h: +79% FT8, +31% FT4.  A station without
### the CPU for it (a Raspberry Pi with a dozen FT8 bands may not have it) sets WD_FT_DECODER="ft8_lib" in wsprdaemon.conf
### to go back to decode_ft8; CPUs in WD_FT_JT9_UNSUPPORTED_CPU_MODELS, and hosts whose ubersdr jt9 isn't built, keep it anyway.
declare WD_FT_DECODER="${WD_FT_DECODER-jt9}"
declare WD_FT_DEPTH="${WD_FT_DEPTH-2}"                    ### WSJT-X's Decode menu: 1 fast, 2 normal, 3 deep
declare WD_FT_FREQ_LOW="${WD_FT_FREQ_LOW-100}"           ### audio Hz; ka9q-radio's FT channels pass audio above 3 kHz
declare WD_FT_FREQ_HIGH="${WD_FT_FREQ_HIGH-4000}"
declare WD_FT_FAST="${WD_FT_FAST-yes}"                   ### jt9 -w 2 and FT8's --fast-subtract: the same decodes, ~40% less CPU (wd-ft-decode.sh)

### CPUs too slow for what WD would otherwise run on them, matched against /proc/cpuinfo's model name (space separated
### substrings; set either to "" in wsprdaemon.conf to turn it off).  W7WKR-1, a Lenovo ThinkCentre M910 with an
### i5-6500T (4 cores, no SMT, no L3 cache allocation), 2026-10-19: at 129.6 Msps radiod's one fft thread took 95% of its
### core; with fft-threads = 2 (radiod-pin-threads.sh puts them on radiod's two cores) and FFTW wisdom measured on it,
### 41% + 36%.  That leaves no room for WSJT-X's jt9 for FT8/FT4 (~1 core for a dozen bands), so it keeps decode_ft8.
declare WD_SLOW_FFT_CPU_MODELS="${WD_SLOW_FFT_CPU_MODELS-i5-6500T}"            ### radiod fft-threads = 2 at 129.6 Msps
declare WD_FT_JT9_UNSUPPORTED_CPU_MODELS="${WD_FT_JT9_UNSUPPORTED_CPU_MODELS-i5-6500T}"   ### WD_FT_DECODER="jt9" refused
function wd_cpu_model_in() {
    local model m
    model=$(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo 2> /dev/null)
    for m in $1; do
        [[ ${model} == *"${m}"* ]] && return 0
    done
    return 1
}

### 0 when WD_FT_DECODER="jt9" and the ubersdr jt9 WD built can be fed files ('jt9 --feed', ubersdr_wsprd PR #2), so the FT
### services decode with it and radiod's [FT8]/[FT4] channels send float.  Else neither: decode_ft8 reads 16-bit files only,
### so the radiod channels and the decoder must change together.  A jt9 from before --feed (the build of an older pin, or
### a new pin still building in the background) waits for the WD start after its build is installed.
function wd_ft_jt9_ready() {
    [[ ${WD_FT_DECODER} == "jt9" && -x ${UBERSDR_JT9_CMD-} ]] && ! wd_cpu_model_in "${WD_FT_JT9_UNSUPPORTED_CPU_MODELS}" \
        && ${UBERSDR_JT9_CMD} -h 2>&1 | grep -q -- '--feed'
}

### Copy SRC to /usr/local/bin/NAME when it differs: the ftX-decode services run as user radio, who can't read WD's home
function wd_install_if_changed() {
    local src=$1 dst=/usr/local/bin/$2
    cmp -s ${src} ${dst} && return 1
    sudo install -m 755 ${src} ${dst} && wd_logger 1 "Installed ${dst}"
    return 0
}

### wd_ft_decoder_setup FT_TYPE SERVICE: return 0 if SERVICE's decoder drop-in changed (so it needs a restart), else 1
function wd_ft_decoder_setup() {
    local ft_type=$1 service=$2
    local dropin=/etc/systemd/system/${service}.d/decoder.conf
    if ! wd_ft_jt9_ready; then
        if [[ ${WD_FT_DECODER} == "jt9" ]] && wd_cpu_model_in "${WD_FT_JT9_UNSUPPORTED_CPU_MODELS}"; then
            wd_logger 1 "WD_FT_DECODER='jt9', but this CPU ($(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)) is in WD_FT_JT9_UNSUPPORTED_CPU_MODELS: it has no room for jt9 beside radiod, so ${service} decodes with ka9q-radio's decode_ft8"
        elif [[ ${WD_FT_DECODER} == "jt9" && ${WD_DECODERS-} == "wsjtx" ]]; then
            wd_logger 1 "WD_FT_DECODER='jt9', but WD_DECODERS='wsjtx' builds no ubersdr jt9, so ${service} decodes with ka9q-radio's decode_ft8"
        elif [[ ${WD_FT_DECODER} == "jt9" && -f ${UBERSDR_FAILED_FILE-/nonexistent} ]]; then
            wd_logger 1 "WD_FT_DECODER='jt9', but the ubersdr build failed (see ${UBERSDR_BUILD_LOG-ubersdr-build.log}), so ${service} decodes with ka9q-radio's decode_ft8"
        elif [[ ${WD_FT_DECODER} == "jt9" ]]; then
            wd_logger 1 "WD_FT_DECODER='jt9', but ${UBERSDR_JT9_CMD-the ubersdr jt9} isn't built yet or has no --feed, so ${service} decodes with ka9q-radio's decode_ft8 until WD next starts"
        fi
        [[ -f ${dropin} ]] || return 1
        wd_logger 1 "${service} goes back to ka9q-radio's decode_ft8"
        sudo rm -f ${dropin}
        sudo systemctl daemon-reload
        return 0
    fi
    local changed=1
    wd_install_if_changed ${UBERSDR_JT9_CMD} wd-jt9 && changed=0
    wd_install_if_changed ${WSPRDAEMON_ROOT_DIR}/wd-ft-decode.sh wd-ft-decode && changed=0
    ### ft8-decode and ft4-decode share those two files, so whichever service is set up second finds them already installed:
    ### it also needs a restart when it started before they were (KJ6MKI 2026-10-24: after the ubersdr pin moved, the FT4 jt9s
    ### kept running the old build because only ft8-decode was restarted)
    local started newest
    started=$(systemctl show ${service} -p ActiveEnterTimestamp --value 2> /dev/null)
    newest=$(stat -c %Y /usr/local/bin/wd-jt9 /usr/local/bin/wd-ft-decode 2> /dev/null | sort -n | tail -1)
    if [[ -n ${started} && -n ${newest} ]] && (( $(date -d "${started}" +%s 2> /dev/null || echo 0) < newest )); then
        wd_logger 1 "${service} started before the wd-jt9 or wd-ft-decode now installed, so it needs a restart"
        changed=0
    fi
    if [[ -f /usr/local/bin/wd-jt9_decode ]]; then
        sudo rm -f /usr/local/bin/wd-jt9_decode && wd_logger 1 "Removed /usr/local/bin/wd-jt9_decode: jt9 --feed replaced it"
    fi
    local want
    want=$(printf '[Service]\n# Written by WD (ka9q-utils.sh wd_ft_decoder_setup): WD_FT_DECODER="jt9".  Set WD_FT_DECODER="ft8_lib" in wsprdaemon.conf to go back to decode_ft8.\nExecStart=\nExecStart=/usr/local/bin/wd-ft-decode %s $DIRECTORY\nEnvironment="WD_FT_DEPTH=%s" "WD_FT_FREQ_LOW=%s" "WD_FT_FREQ_HIGH=%s" "WD_FT_FAST=%s"\n' \
                  ${ft_type} ${WD_FT_DEPTH} ${WD_FT_FREQ_LOW} ${WD_FT_FREQ_HIGH} ${WD_FT_FAST})
    if [[ "$(cat ${dropin} 2> /dev/null)" != "${want}" ]]; then
        sudo mkdir -p ${dropin%/*}
        echo "${want}" | sudo tee ${dropin} > /dev/null
        sudo systemctl daemon-reload
        wd_logger 1 "${service} now decodes with WSJT-X's jt9 (depth ${WD_FT_DEPTH}, ${WD_FT_FREQ_LOW}-${WD_FT_FREQ_HIGH} Hz)"
        changed=0
    fi
    return ${changed}
}

function ka9q-ft-setup() 
{
    local rc

    if [[ "${KA9Q_RUNS_ONLY_REMOTELY}" == "yes" ]]; then
        wd_logger 1 "KA9Q_RUNS_ONLY_REMOTELY=='yes', so don't install the FT8/4 services"
        return 0
    fi

    local ft_type=${1}        ## must be 'ft4' or 'ft8'

    local ka9q_ft_tmp_dir=${KA9Q_FT_TMP_ROOT}/${ft_type}       ### The ftX-decoded will create this directory and put the wav files it needs in it.  We don't need to create it.

    ### Since May 2025 ka9q-radio decodes of each FT4/8 band is performed by a pair of systemctl daemons.
    ### The ftX-decode dameon reads wav files created by the ftX-record daemon (which is an instance of pcmrecord).
    ### It is created by a 'sudo make install' in the ka9q-radion directory and doesn't need any per-site customization

    ### First stop and deactivate the legacy ftX-decoded.service
    local legacy_ft_decoded_service_name="${ft_type}-decoded.service"
    local legacy_ft_decoded_service_file_path="/etc/systemd/system/${legacy_ft_decoded_service_name}"
    sudo systemctl list-unit-files | grep -q ${legacy_ft_decoded_service_name}
    rc=$? ; if (( rc )); then
        wd_logger 2 "Found no legacy ${legacy_ft_decoded_service_name} which would need to be disabled"
    else
        wd_logger 1 "Found a legacy ${legacy_ft_decoded_service_name} which needs to be stopped and disabled"
        sudo systemctl stop    ${legacy_ft_decoded_service_name}
        sudo systemctl disable ${legacy_ft_decoded_service_name}
        sudo rm ${legacy_ft_decoded_service_file_path}
        sudo systemctl daemon-reexec
    fi

    local service_restart_needed="no"
    local ft_decode_service_file_name="${ft_type}-decode.service"
    local ft_decode_systemd_service_file_path="/etc/systemd/system/${ft_decode_service_file_name}"
    if [[ -f ${ft_decode_systemd_service_file_path} ]]; then
        wd_logger 2 "Found the expected service file '${ft_decode_systemd_service_file_path}'"
    else
        wd_logger 1 "Can't find the service file '${ft_decode_systemd_service_file_path}' because it is not automatically installed by ka9q-radio" 
        local ka9q_template_ft_decode_service_file_path="${KA9Q_RADIO_DIR}/service/${ft_decode_service_file_name}"
        if [[ ! -f ${ka9q_template_ft_decode_service_file_path} ]]; then
            wd_logger 1 "ERROR: can't find the expected template file ${ka9q_template_ft_decode_service_file_path}, so force an abort"
            echo ${force_abort}
        fi
        sudo cp -p ${ka9q_template_ft_decode_service_file_path} ${ft_decode_systemd_service_file_path}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'sudo cp -p ${ka9q_template_ft_decode_service_file_path} ${ft_decode_systemd_service_file_path}' => ${rc},  so force an abort"
            echo ${force_abort}
        fi
        wd_logger 1 "Copied the service file template ${ka9q_template_ft_decode_service_file_path} to ${ft_decode_systemd_service_file_path}"
        service_restart_needed="yes"
    fi
    ### We have the ftX-decode@.service file 

    ### To start it we need its conf file
    local ft_decode_conf_file_name="${ft_type}-decode.conf"
    local ka9q_ft_decode_conf_file_path="${KA9Q_RADIOD_CONF_DIR}/${ft_decode_conf_file_name}"
    if [[ ! -f ${ka9q_ft_decode_conf_file_path} ]]; then
        wd_logger 1 "Can't find expected ${ka9q_ft_decode_conf_file_path}, so copy the template file to it"
        local ka9q_template_ft_decode_conf_file_path="${KA9Q_RADIO_DIR}/config/${ft_decode_conf_file_name}"
        if [[ ! -f ${ka9q_template_ft_decode_conf_file_path} ]]; then
            wd_logger 1 "ERROR: can't file expected template file '${ka9q_template_ft_decode_conf_file_path}', so force an abort"
            echo ${force_abort}
        fi
        sudo sed '/^[[:space:]]*$/d' ${ka9q_template_ft_decode_conf_file_path} > ${ka9q_ft_decode_conf_file_path}     ### remove the blank lines from the template file
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'sudo cp -p ${ka9q_template_ft_decode_conf_file_path} ${ka9q_ft_decode_conf_file_path}' => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        wd_logger 1 "Copied the conf file template ${ka9q_template_ft_decode_conf_file_path} to ${ka9q_ft_decode_conf_file_path}"
        service_restart_needed="yes"
    fi
    ### We have its conf file

    ### ka9q-radio decodes each mode from ONE spool directory, and the ftX-decode@.service template shares
    ### /etc/radio/ftX-decode.conf and /var/lib/ka9q-radio/ftX with the plain ftX-decode.service.  So an enabled
    ### instance is not a second receiver's decoder, it is a duplicate racing the real one over the same wav files:
    ### "Attempt to open existing lockfile ... No such file or directory", and decodes lost to whichever process
    ### deletes the file first.  ON5KQ ran ft4-decode@1 and ft8-decode@1 next to the real pair for a year.  Only the
    ### first RX888's FT4/FT8 are decoded, so retire any instance unit, whether it is merely enabled or running.
    local -a ft_decode_instance_list=()
    mapfile -t ft_decode_instance_list < <(
        { systemctl list-units --all --no-legend "${ft_type}-decode@*.service" 2>/dev/null | awk '{print $1}'
          ls /etc/systemd/system/multi-user.target.wants/${ft_type}-decode@*.service 2>/dev/null | xargs -r -n1 basename
        } | grep "^${ft_type}-decode@" | sort -u )
    if (( ${#ft_decode_instance_list[@]} )); then
        wd_logger 1 "Retiring duplicate FT decoder instance(s) which race ${ft_decode_service_file_name} over the same spool directory: ${ft_decode_instance_list[*]}"
        local ft_decode_instance
        for ft_decode_instance in "${ft_decode_instance_list[@]}"; do
            sudo systemctl disable --now "${ft_decode_instance}" >& /dev/null
        done
    fi

    ### decode_ft8 writes /var/log/ftX.log through the C library's locale, so on a station whose system
    ### locale uses a decimal COMMA the log reads "+0,72 18.102.022,3" instead of "+0.80 21,076,446.3".
    ### pskreporter-sender's line regex has (?P<dt>[-+.0-9]+), which has no comma in it, so every line
    ### fails to parse and the uploader reports "Uploaded 0 spots total" forever -- decoding looks
    ### perfectly healthy the whole time.  OE3GBB (LANG=de_AT.UTF-8) had never uploaded a single FT4 or
    ### FT8 spot for this reason.  A log two programs exchange must not depend on the operator's
    ### language, so pin the decoder's numeric locale.  It must be LANG: ka9q-radio's jt-decoded.c does
    ###     char const * locale = getenv("LANG"); setlocale(LC_ALL,locale);
    ### so it reads $LANG and hands it straight to setlocale, and LC_ALL alone is IGNORED -- setting only
    ### LC_ALL=C looks right, survives a restart, shows up in /proc/PID/environ, and changes nothing at
    ### all.  Set both, and LANG is the one doing the work.  This affects only number and date
    ### formatting inside this daemon; the operator's own shell is untouched.
    local ft_decode_dropin_dir="/etc/systemd/system/${ft_decode_service_file_name}.d"
    local ft_decode_locale_dropin="${ft_decode_dropin_dir}/locale.conf"
    if [[ ! -f ${ft_decode_locale_dropin} ]] || ! grep -q 'LANG=C' ${ft_decode_locale_dropin} ; then
        wd_logger 1 "Pinning ${ft_decode_service_file_name} to the C numeric locale so ${ft_type}.log stays machine-readable for pskreporter-sender"
        sudo mkdir -p ${ft_decode_dropin_dir}
        printf '[Service]\nEnvironment="LANG=C"\nEnvironment="LC_ALL=C"\n' | sudo tee ${ft_decode_locale_dropin} > /dev/null
        sudo systemctl daemon-reload
        service_restart_needed="yes"
    fi

    ### decode_ft8, or WSJT-X's jt9 one per band (WD_FT_DECODER)
    if wd_ft_decoder_setup ${ft_type} ${ft_decode_service_file_name}; then
        service_restart_needed="yes"
    fi

    ### Start it up
    local ft_service_file_instance_name=${ft_decode_service_file_name}
    if [[ ${service_restart_needed} == "no" ]] && sudo systemctl status ${ft_service_file_instance_name}  >& /dev/null; then
        wd_logger 2 "${ft_service_file_instance_name} is running and its conf file is never changed, so it doesn't need to be restarted"
    else
        wd_logger 2 "service_restart_needed='${service_restart_needed}' OR ${ft_service_file_instance_name} is not running, so it needs to be started"
        sudo systemctl daemon-reload
        sudo systemctl restart ${ft_service_file_instance_name}  >& /dev/null
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: failed to restart ${ft_service_file_instance_name} => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        wd_logger 2 "Restarted service  ${ft_service_file_instance_name}"
    fi

    ### Ensure that it will run at startup
    if sudo systemctl is-enabled ${ft_service_file_instance_name} >& /dev/null ; then
        wd_logger 2 "${ft_service_file_instance_name} is enabled, so it doesn't need to be enabled"
    else
        wd_logger 1 "${ft_service_file_instance_name} is not enabled, so it needs to be enabled so it will start after a linux boot"
        sudo systemctl enable ${ft_service_file_instance_name} >& /dev/null
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: failed to enable ${ft_service_file_instance_name} => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        wd_logger 1 "Enabled service ${ft_service_file_instance_name}"
    fi
    ### The ftX-decode daemon is set up

    ### Setup the ftX-record daemon
    ### The wav files are created by the ftX-record daemon which listens to the multicast stream defined in /etc/radio/radiod@.....conf and outputs a series of wav files
    ### Since sites with multiple RX88s will be sending to different MC addresses, the ftX-record dameon may need to be modified to listen on that MC address
    service_restart_needed="no"
    local ft_record_service_name="${ft_type}-record.service"           ### Unlike the new ftX-decode service above, the ftX-record service name and .service file name are the same
    local ft_record_service_file_name="${ft_record_service_name}"       
    local ft_record_systemd_service_file_path="/etc/systemd/system/${ft_record_service_file_name}"
    if [[ -f ${ft_record_systemd_service_file_path} ]]; then
        wd_logger 2 "Found the expected service file '${ft_record_systemd_service_file_path}'"
    else
        wd_logger 1 "Can't find the service file '${ft_record_systemd_service_file_path}' because it is not automatically installed by ka9q-radio" 
        local ka9q_template_ft_record_service_file_path="${KA9Q_RADIO_DIR}/service/${ft_record_service_file_name}"
        if [[ ! -f ${ka9q_template_ft_record_service_file_path} ]]; then
            wd_logger 1 "ERROR: can't find the expected template file ${ka9q_template_ft_record_service_file_path}, so force an abort"
            echo ${force_abort}
        fi
        sudo cp -p ${ka9q_template_ft_record_service_file_path} ${ft_record_systemd_service_file_path}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'sudo cp -p ${ka9q_template_ft_record_service_file_path} ${ft_record_systemd_service_file_path}' => ${rc},  so force an abort"
            echo ${force_abort}
        fi
        wd_logger 1 "Copied the service file template ${ka9q_template_ft_record_service_file_path} to ${ft_record_systemd_service_file_path}"
        service_restart_needed="yes"
    fi
    ### We have the ftX-record.service file 

    wd_logger 2 "Find the ka9q conf file"
    local radiod_conf_file_name
    ka9q-get-configured-radiod "radiod_conf_file_name"
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't find expected 'radiod_conf_file_name, so force an abort'"
        echo ${force_abort}
    fi
    wd_logger 2 "Found the radiod conf file is '${radiod_conf_file_name}'"

    wd_logger 2 "Find the multicast DNS name of the ${ft_type^^} stream in radiod_conf_file_name=${radiod_conf_file_name}"
    local dns_name
    get_conf_section_variable "dns_name" ${radiod_conf_file_name} ${ft_type^^} "data"
    rc=$? ; if (( rc )); then
        ### Don't take WD down over the FT8/FT4 sections: WSPR recording doesn't depend on them.  -1 => also print to the terminal
        wd_logger -1 "ERROR: can't find a 'data = ...' line in the [${ft_type^^}] section of ${radiod_conf_file_name}, so ${ft_type} recording isn't set up.  Check that file for a malformed or missing [${ft_type^^}] section ('sudo journalctl -u radiod@' names any line radiod itself rejects)"
        return 1
    fi
    wd_logger 2 "Found the multicast DNS name of the ${ft_type^^} stream is '${dns_name}'"

    local ft_record_conf_file_name="${ft_type}-decode.conf"     ### ftX-record.service file gets its MCAST from /etc/radio/ftX-decode.conf
    local ft_record_conf_file_path="${KA9Q_RADIOD_CONF_DIR}/${ft_record_conf_file_name}"
    local mcast_line="MCAST=${dns_name}"
    local directory_line="DIRECTORY=${ka9q_ft_tmp_dir}" 

    local needs_update="no"

    if [[ ! -f ${ft_record_conf_file_path} ]]; then
        wd_logger 1 "File '${ft_record_conf_file_path}' doesn't exist, so create it"
        touch ${ft_record_conf_file_path}
        needs_update="yes"
    fi
    if ! grep -q "${mcast_line}" ${ft_record_conf_file_path} ; then
        wd_logger 1 "File '${ft_record_conf_file_path}' doesn't contain the expected multicast line '${mcast_line}', so recreate the file"
        needs_update="yes"
    fi
    if ! grep -q "${directory_line}" ${ft_record_conf_file_path} ; then
         wd_logger 1 "File '${ft_record_conf_file_path}' doesn't contain the expected directory line '${directory_line}', so recreate the file"
        needs_update="yes"
    fi

    if [[ ${needs_update} != "yes" ]]; then
        wd_logger 2 "File '${ft_record_conf_file_path}' is correct, so no update is needed"
    else
        echo "${mcast_line}"      >  ${ft_record_conf_file_path}
        echo "${directory_line}"  >> ${ft_record_conf_file_path}
        wd_logger 1 "Created ${ft_record_conf_file_path} which contains:\n$(<  ${ft_record_conf_file_path})"
        service_restart_needed="yes"
    fi

    getent group "radio" > /dev/null 2>&1
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: the expected group 'radio' created by ka9q-radio doesn't exist, so force an abort"
        echo ${force_abort}
    fi

    local group_owner=$( stat -c "%G" ${ft_record_conf_file_path} )
    if [[ ${group_owner} != "radio" ]]; then
        wd_logger 1 "'${ft_record_conf_file_path}' is owned by group '${group_owner}', not the required group 'radio', so change the ownership"
        sudo chgrp "radio" ${ft_record_conf_file_path}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'sudo chgrp "radio" ${ft_record_conf_file_path}' => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        service_restart_needed="yes"
    fi

    if [[ ${service_restart_needed} == "no" ]] && ! sudo systemctl status ${ft_record_service_name}  >& /dev/null; then
        wd_logger 2 "service_restart_needed='${service_restart_needed}' but ${ft_record_service_name} is not running, so it needs to be started"
        service_restart_needed="yes"
    else
        wd_logger 2 "${ft_record_service_name} is running and its conf file hasn't changed, so it doesn't need to be restarted"
    fi
    if [[ ${service_restart_needed} == "yes" ]]; then
        sudo systemctl restart ${ft_record_service_name}  >& /dev/null
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: failed to restart ${ft_record_service_name} => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        wd_logger 2 "Restarted service ${ft_record_service_name}"
    fi
    if sudo systemctl is-enabled ${ft_record_service_name} >& /dev/null ; then
        wd_logger 2 "${ft_record_service_name} is enabled, so it doesn't need to be enabled"
    else
        wd_logger 1 "${ft_record_service_name} is not enabled, so it needs to be enabled so it will start after a linux boot"
        sudo systemctl enable ${ft_record_service_name} >& /dev/null
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: failed to enable ${ft_record_service_name} => ${rc}, so force an abort"
            echo ${force_abort}
        fi
        wd_logger 1 "Enabled service ${ft_record_service_name}"
    fi

    ### Ensure that the logrotate service is configured to archive the /var/log/ft[48].log files so they don't grow to an unbounded size
    local ft_log_file_name="/var/log/${ft_type}.log"
    local logrotate_job_file_path="/etc/logrotate.d/${ft_type}.rotate"
    local create_job_file="no"
    if [[ ! -f ${logrotate_job_file_path} ]]; then
        wd_logger 1 "Found no '${logrotate_job_file_path}', so create it"
        create_job_file="yes"
    elif ! grep -q 'maxsize'  ${logrotate_job_file_path}; then
         wd_logger 1 "Job file '${logrotate_job_file_path}' is missing the 'maxsize 1M' line, so recreate the file"
        create_job_file="yes"
    else
         wd_logger 2 "Logrotate file exists"
    fi
    if [[ ${create_job_file} == "yes" ]]; then
        echo "${ft_log_file_name} {
        maxsize 1M
        rotate 4
        daily
        missingok
        notifempty
        compress
        delaycompress
        copytruncate
} " > /tmp/${ft_type}.rotate
        sudo cp /tmp/${ft_type}.rotate ${logrotate_job_file_path}
        sudo chmod 644  ${logrotate_job_file_path}
        wd_logger 1 "Added new logrotate job '${logrotate_job_file_path}' to keep '${ft_log_file_name}' clean"
    else
        wd_logger 2 "Found '${logrotate_job_file_path}', so is configured properly so no need to change it"
    fi

    local target_file=$(sed -n 's;\(^/[^ ]*\).*;\1;p' ${logrotate_job_file_path})
    if [[ "${target_file}" == "${ft_log_file_name}" ]]; then
        wd_logger 2 "'${target_file}' is the required '${ft_log_file_name}' in '${logrotate_job_file_path}', so no changes are needed"
    else
        wd_logger 1 "'${target_file}' is not the required '${ft_log_file_name}' in '${logrotate_job_file_path}, so fix it'"
        sudo sed -i "s;^/[^{]*;${ft_log_file_name} ;" ${logrotate_job_file_path}
    fi

    wd_logger 2 "Setup complete"
    return 0
}

function build_ka9q_ft8() {
    local project_subdir=$1
    local project_logfile="${project_subdir}_build.log"
    local rc

    wd_logger 2 "Starting"
    ( cd ${project_subdir}; if make; then sudo make install ; fi ; exit $? ) >& ${project_logfile}
    rc=$? ; if (( rc )); then
        cd ${start_pwd} > /dev/null
        wd_logger 1 "ERROR: 'make' => ${rc}"
        return ${rc}
    fi

    local save_rc=0
    local ft_type
    for ft_type in ft8 ft4 ; do
        ka9q-ft-setup ${ft_type}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: ka9q-jt-setup() ${ft_type} => ${rc}"
            save_rc=${rc}
        else
            wd_logger 2 "Setup of ${ft_type} service is complete"
        fi
    done
    wd_logger 2 "Done"

   return 0
}

declare KA9Q_PSK_REPORTER_URL="https://github.com/pjsg/ftlib-pskreporter.git"
declare KA9Q_PSK_REPORTER_DIR="${WSPRDAEMON_ROOT_DIR}/ftlib-pskreporter"

function build_psk_uploader() {
    local project_subdir=$1
    local rc
    local psk_services_restart_needed="yes"

    wd_logger 2 "Start"
    if [[ "${KA9Q_RUNS_ONLY_REMOTELY}" == "yes" ]]; then
        wd_logger 1 "KA9Q_RUNS_ONLY_REMOTELY=='yes', so don't install psk_uploader"
        return 0
    fi

    python3 -c "import docopt" 2> /dev/null
    rc=$? ; if (( rc == 0 )) ; then
        wd_logger 2 "python docopt can be imported, so all needed libraries are presemt"
    else
        wd_logger 1 " python3 -c 'import  docopt' => ${rc}.  So run 'apt' to install it"
        sudo apt update
        sudo apt install python3-docopt
        rc=$? ; if (( rc == 0 )); then
            ### On Linux Mint a sucessful apt install isn't necessarily enough, so test again
            python3 -c "import docopt" #2> /dev/null
            rc=$? ; if (( rc == 0 )) ; then
                wd_logger 1 "'apt install python3-docopt' installed missing docopt"
            else
                wd_logger 1 "python3 -c import docopt' failed to install the docopt needed, so try pip install"
                python3 -m pip install docopt 2>/dev/null
                rc=$? ; if (( rc )) ; then
                    wd_logger 1 "ERROR: 'python3 -m pip install docopt' => ${rc}, so can't run pskluploader"
                    return 1
                else
                    wd_logger 1 " python3 -m pip install docopt was successful"
                    python3 -c "import docopt" 2> /dev/null
                    rc=$? ; if (( rc )) ; then
                        wd_logger 1 "ERROR: But 'python3 -c import docopt'' still doesn't run"
                        return 2
                    else
                        wd_logger 1 "And 'python3 -c import docopt'' now runs"
                    fi
                fi
            fi
        else
            pip3 -h >& /dev/null 
            rc=$? ; if (( rc == 0 )); then
                wd_logger 1 "pip3 is installed"
            else
                wd_logger 1 "pip3 -h => ${rc}.  So need to install pip3"
                sudo apt install python3-pip -y
                rc=$? ; if (( rc == 0 )); then
                    wd_logger 1 "apt installed pip3"
                else
                    wd_loggger 1 "ERROR: sudo apt install python-pip -> ${rc}, so force abort"
                    echo ${force_abort}
                fi
            fi
            ### On a PEP-668 'externally managed' Python a system wide 'pip install' is refused unless
            ### '--break-system-packages' is given.  This used to name the releases it knew about, which
            ### is why Ubuntu 26.04 was missed: it ships /usr/lib/python3.14/EXTERNALLY-MANAGED and would
            ### have failed here (KI4AFE, 2026-09-14 -- only masked because docopt was already an apt
            ### package).  Look for the marker the way install_python_package() in config-utils.sh does,
            ### so the next release after this one needs no edit.  The version tests remain as a fallback.
            local pip3_extra_args=""
            if ls /usr/lib/python3*/EXTERNALLY-MANAGED >& /dev/null || [[ ${VERSION_ID} =~ ^1[23]$ || ${VERSION_ID} == "24.04" ]]; then
                pip3_extra_args="--break-system-packages"
                wd_logger 1 "Adding extra args to pip: ${pip3_extra_args}"
            fi
            pip3 install docopt ${pip3_extra_args}
            rc=$? ; if (( rc == 0 )); then
                wd_logger 1 "Successfully ran python3 -c 'import  docopt'"
            else
                wd_logger 1 "ERROR: 'pip3 install docopt' => ${rc}, so force abort"
                echo ${force_abort}
            fi
        fi
    fi

    ### Ensure that the two executables are in /usr/local/bin/
    local psk_executable_list=( pskreporter-sender  pskreporter.py )
    local executable_file
    for executable_file in ${psk_executable_list[@]}; do
        local template_file_path="$( realpath ${project_subdir}/${executable_file} )"
        local execute_dest_file_path="/usr/local/bin/${executable_file}"
        if [[ ! -f  ${execute_dest_file_path} ]]; then
            wd_logger 2 "${execute_dest_file_path} differs from ${template_file_path}, so update it"
            sudo cp -p ${template_file_path} ${execute_dest_file_path}
        fi
        if cmp ${template_file_path} ${execute_dest_file_path} ; then
            wd_logger 2 "${execute_dest_file_path} is up to date"
        else
            wd_logger 2 "${execute_dest_file_path} differs from ${template_file_path}, so update it"
            sudo cp -p ${template_file_path} ${execute_dest_file_path}
        fi
    done
 
    local pskreporter_service_file_name="pskreporter@.service"                                              ### This template file is part of the package
    local template_file_path="$(realpath ${project_subdir}/${pskreporter_service_file_name})"
    local pskreporter_systemd_service_file_path="/etc/systemd/system/${pskreporter_service_file_name}"      ### It should be copied to the /etc/systemd/system/ directory

    local needs_systemctl_daemon_reload="no"  
    local needs_systemctl_restart="no"  
    if [[ -f ${pskreporter_systemd_service_file_path} ]]; then
        wd_logger 2 "${pskreporter_systemd_service_file_path} exists.  Check to see if it needs to be updated"
    else
        local template_file_path="$(realpath ${project_subdir}/${pskreporter_service_file_name})"
        wd_logger 1 "Missing ${pskreporter_systemd_service_file_path}, so creating it from ${template_file_path}"
        sudo cp ${template_file_path} ${pskreporter_systemd_service_file_path}
        needs_systemctl_daemon_reload="yes"
    fi

    ### Update the service file if needed
    local tmp_service_file_path="/tmp/${pskreporter_systemd_service_file_path##*/}"
    cp -p ${pskreporter_systemd_service_file_path} ${tmp_service_file_path}
    if grep -q "User=recordings"  ${tmp_service_file_path} ; then
        sed -i "s/User=recordings/User=${USER}/"  ${tmp_service_file_path}
        wd_logger 1 "'Changed 'User=recordings' to 'User=${USER}' in  ${tmp_service_file_path}"
    fi
    if ! grep -q "Group=radio"  ${tmp_service_file_path} ; then
        local my_group=$(id -gn)
        sed -i "s/Group=radio/Group=${my_group}/"  ${tmp_service_file_path}
        wd_logger 2 "'Changed 'Group=radio' to 'Group=${my_group}' in  ${tmp_service_file_path}"
    fi
    if ! grep -q "Environment=" ${tmp_service_file_path} ; then
        sed -i "/ExecStart=/i\\
        Environment=\"TZ=UTC\"" ${tmp_service_file_path}
        wd_logger 1 "Added 'Environment=\"TZ=UTC\"' to ${tmp_service_file_path}"
    fi
    ### add '--tcp' if it is missing
    sed -i '/ExecStart=.*pskreporter-sender/ {/--tcp/! s/pskreporter-sender/pskreporter-sender --tcp/}'  ${tmp_service_file_path}
    ### add '--software="${WD_SOFTWARE_VERSION}"' if it is missing.  systemd expands ${WD_SOFTWARE_VERSION} from the
    ### per-instance EnvironmentFile /etc/radio/%i-pskreporter.conf, whose value is managed in the ft_type loop below.
    sed -i '/ExecStart=.*pskreporter-sender/ {/--software/! s|pskreporter-sender|pskreporter-sender --software="${WD_SOFTWARE_VERSION}"|}'  ${tmp_service_file_path}
    ### add '$WD_PSK_OPTIONS' if it is missing: unbraced, so systemd splits it into words and drops it when empty.  The ft_type
    ### loop below sets it per instance in /etc/radio/%i-pskreporter.conf: '--snr' while the services decode with jt9 (see
    ### wd_ft_jt9_ready()), whose ftX.log has WSJT-X's SNR where decode_ft8's has its sync score, else empty.
    sed -i '/ExecStart=.*pskreporter-sender/ {/WD_PSK_OPTIONS/! s|pskreporter-sender|pskreporter-sender $WD_PSK_OPTIONS|}'  ${tmp_service_file_path}

    if diff ${tmp_service_file_path} ${pskreporter_systemd_service_file_path} > /dev/null ; then
        wd_logger 2 "The service file has not beeen changed"
    else
        wd_logger 1 "The service file needs to be changed, so update ${pskreporter_systemd_service_file_path}"
        sudo cp ${tmp_service_file_path} ${pskreporter_systemd_service_file_path}
        needs_systemctl_daemon_reload="yes"
    fi
    if [[ ${needs_systemctl_daemon_reload} == "yes" ]]; then
        wd_logger 1 "Beacuse ${tmp_service_file_path} changed we need to execute a 'sudo systemctl daemon-reload'.  Later, after the conf files have been modified or created, will also need to do a 'sudo systemctl restart...'"
        sudo systemctl daemon-reload 
        needs_systemctl_restart="yes"
    fi

    ### Phil's templates /etc/radio/ don't have group write, so make sure we can write to them if WD modifies them
    sudo chmod g+w ${KA9Q_RADIOD_CONF_DIR}/*
 
    ### The pskreporter '--software=' value reported for every ftX instance.  Defaults to 'WD_' plus the WD release
    ### version without the churning '-<git-commit-count>' suffix (e.g. 'WD_3.3.2'); override with PSK_SOFTWARE_VERSION=... in WD.conf.
    local wd_software_version="${PSK_SOFTWARE_VERSION:-WD_${VERSION%%-*}}"

    local ft_type
    for ft_type in ft4 ft8 wspr; do
        local psk_conf_file="${KA9Q_RADIOD_CONF_DIR}/${ft_type}-pskreporter.conf"
        wd_logger 2 "Checking and updating  ${psk_conf_file}"
        if [[ ! -f ${psk_conf_file} ]]; then
            wd_logger 1 "Creating missing ${psk_conf_file}"
            touch ${psk_conf_file}
        fi
        local variable_line
        variable_line="MODE=${ft_type}"
        if grep -q "${variable_line}" ${psk_conf_file} ; then
            wd_logger 2 "Found the correct 'MODE=${ft_type}' line in ${psk_conf_file}, so no need to change ${psk_conf_file}"
        else
            grep -v "MODE=" ${psk_conf_file} > ${psk_conf_file}.tmp
            echo "${variable_line}" >> ${psk_conf_file}.tmp
            wd_logger 1 "Added or replaced invalid 'MODE=' line in  ${psk_conf_file} with '${variable_line}'"
            mv  ${psk_conf_file}.tmp  ${psk_conf_file}
            needs_systemctl_restart="yes"
        fi

        ### --snr only for an FT log written by WSJT-X's jt9, and only if this pskreporter-sender has the option (the
        ### fork pinned above; ftlib-pskreporter before it would refuse '--snr' and the service would not start)
        local psk_options=""
        if [[ ${ft_type} != "wspr" ]] && wd_ft_jt9_ready && grep -q -- '--snr' ${KA9Q_PSK_REPORTER_DIR}/pskreporter-sender 2> /dev/null; then
            psk_options="--snr"
        fi
        if ! grep -qx "WD_PSK_OPTIONS=${psk_options}" ${psk_conf_file} ; then
            grep -v "^WD_PSK_OPTIONS=" ${psk_conf_file} > ${psk_conf_file}.tmp
            echo "WD_PSK_OPTIONS=${psk_options}" >> ${psk_conf_file}.tmp
            mv ${psk_conf_file}.tmp ${psk_conf_file}
            wd_logger 1 "Set 'WD_PSK_OPTIONS=${psk_options}' in ${psk_conf_file}"
            needs_systemctl_restart="yes"
        fi

        ### The decodes find the ftX.log and wspr.log files in /var/log
        local ft_type_tmp_root_dir="/var/log"

        local ft_type_log_file_name="${ft_type_tmp_root_dir}/${ft_type}.log"
        if [[ ! -f ${ft_type_log_file_name} ]]; then
            sudo touch ${ft_type_log_file_name}
            wd_logger 1 "WARNING: can't find expected file '${ft_type_log_file_name}'"
        fi

        local variable_line="FILE=${ft_type_log_file_name}"
        if grep -q "${variable_line}" ${psk_conf_file} ; then
            wd_logger 2 "Found the correct ${variable_line}' line in ${psk_conf_file}, so no need to change ${psk_conf_file}"
        else
            grep -v "FILE=" ${psk_conf_file} > ${psk_conf_file}.tmp
            echo "${variable_line}" >> ${psk_conf_file}.tmp
            wd_logger 1 "Added or replaced invalid 'FILE=' line in  ${psk_conf_file} with '${variable_line}'"
            mv  ${psk_conf_file}.tmp  ${psk_conf_file}
            needs_systemctl_restart="yes"
        fi

        local config_variable
        for config_variable in CALLSIGN LOCATOR ANTENNA; do
            local config_value
            wd_get_config_value "config_value" ${config_variable}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'wd_get_config_value "config_value" ${config_variable}' => ${rc}, so force an abort"
                echo ${force_abort}
            fi
            local variable_line="${config_variable}=${config_value}"
            if grep -wq "${variable_line}" ${psk_conf_file} ; then
                wd_logger 2 "Found expected '${variable_line}' line in ${psk_conf_file}"
            else
                grep -v "${config_variable}=" ${psk_conf_file} > ${psk_conf_file}.tmp
                echo "${variable_line}" >> ${psk_conf_file}.tmp
                wd_logger 1 "Added or replaced invalid '${config_variable}=' line in ${psk_conf_file} with '${variable_line}'"
                mv  ${psk_conf_file}.tmp  ${psk_conf_file}
                needs_systemctl_restart="yes"
            fi
        done

        ### Ensure the conf file declares WD_SOFTWARE_VERSION so the service's --software arg reports the WD version
        local variable_line="WD_SOFTWARE_VERSION=${wd_software_version}"
        if grep -Fq "${variable_line}" ${psk_conf_file} ; then
            wd_logger 2 "Found expected '${variable_line}' line in ${psk_conf_file}"
        else
            grep -v "WD_SOFTWARE_VERSION=" ${psk_conf_file} > ${psk_conf_file}.tmp
            echo "${variable_line}" >> ${psk_conf_file}.tmp
            wd_logger 1 "Added or replaced 'WD_SOFTWARE_VERSION=' line in ${psk_conf_file} with '${variable_line}'"
            mv  ${psk_conf_file}.tmp  ${psk_conf_file}
            needs_systemctl_restart="yes"
        fi

        sudo systemctl status pskreporter@${ft_type} >& /dev/null
        rc=$? ; if (( rc )); then
            wd_logger 2 "'sudo systemctl status pskreporter@${ft_type}' => ${rc}, so restart it"
            needs_systemctl_restart="yes"
        fi

        if [[ ${needs_systemctl_restart} == "yes" || ${psk_services_restart_needed} == "yes" ]]; then
            wd_logger 2 "Executing a 'sudo systemctl restart "
            sudo systemctl restart pskreporter@${ft_type}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'sudo systemctl restart pskreporter@${ft_type}' => ${rc}, so force an abort"
                echo ${force_abort}
            fi
        fi
        wd_logger 2 "Done checking and updating  ${psk_conf_file}"
    done
    wd_logger 2 "Finished creating or updating the ftX-pskreporter.conf files"
    return 0
}

### These are the 64-bit time_t names, which arrived in Ubuntu 24.04 and Debian 13 and are what every
### release since those calls them.  Testing for 24.04 alone meant a 26.04 host quietly built onion
### without them (KI4AFE, 2026-09-14; it linked only because the libraries happened to be installed).
### Test "that transition or later": a VERSION_ID with a dot is Ubuntu style (24.04, 26.04), one
### without is Debian (13).  Kept as a string test rather than asking apt, because this runs at source
### time on every WD command and must stay free.
declare ONION_LIBS_NEEDED="libgnutls28-dev libgcrypt20-dev cmake"
if awk -v version="${VERSION_ID-0}" 'BEGIN { split(version, field, "."); major = field[1] + 0
        exit !( (field[2] == "" && major >= 13) || (field[2] != "" && major >= 24) ) }' 2>/dev/null; then
    ONION_LIBS_NEEDED="${ONION_LIBS_NEEDED} libgnutls30t64 libgcrypt20"
fi

### WD's patch to libonion's onion_websocket_call(): it ignored poll()'s revents and called a callback that left a frame's bytes
### unread again and again, so one websocket could keep a ka9q-web thread at 100% of a CPU for as long as it ran (KX4AZ-T,
### 2026-10-27: two such threads, no client connected).  Upstream onion (and ka9q's fork) have the same loop.
declare ONION_WD_PATCH="${WSPRDAEMON_ROOT_DIR}/patches/onion-websocket-no-spin.patch"

function build_onion() {
    local project_subdir=$1
    local project_logfile="${project_subdir}-build.log"

    ### Applied for the build and taken out again afterwards (below), so the checkout stays clean for pull_commit(): a modified
    ### websocket.c would make 'git checkout' of a new ONION_COMMIT refuse to run.  Rebuilding the same source gives the same
    ### library, so the ka9q-web restart below only happens when the installed library really changes.
    local onion_patched="no"
    if [[ -f ${ONION_WD_PATCH} ]]; then
        if ( cd ${project_subdir} && git apply --reverse --check ${ONION_WD_PATCH} ) > /dev/null 2>&1 ; then
            wd_logger 2 "${ONION_WD_PATCH##*/} is already applied to ${project_subdir}"
            onion_patched="yes"
        elif ( cd ${project_subdir} && git apply ${ONION_WD_PATCH} ) > /dev/null 2>&1 ; then
            wd_logger 2 "Applied ${ONION_WD_PATCH##*/} to ${project_subdir} for this build"
            onion_patched="yes"
        else
            wd_logger 1 "WARNING: ${ONION_WD_PATCH##*/} does not apply to ${project_subdir} at $(cd ${project_subdir} && git rev-parse --short HEAD), so ka9q-web may again spin on a dead websocket.  The patch needs updating for this onion"
        fi
    fi
    ### A running ka9q-web keeps the libonion it started with, so note what is installed now and restart them if it changes
    local lib_before; lib_before=$( md5sum $(readlink -f /usr/local/lib/libonion.so.0 2>/dev/null) 2>/dev/null | cut -d' ' -f1 )

    wd_logger 2 "Building ${project_subdir}"
    (
    cd ${project_subdir}
    mkdir -p build
    cd build
    ### onion's CMakeLists.txt declares 'cmake_minimum_required (VERSION 2.8)' which CMake >= 4 rejects, and its
    ### tools (e.g. opack.c) use K&R-style empty-parens prototypes which GCC >= 14 (Ubuntu 24.04/26.04) rejects when
    ### the default C standard is C23.  CMAKE_POLICY_VERSION_MINIMUM lets the old project configure, and -std=gnu17
    ### restores the pre-C23 prototype semantics so the onion library and tools compile.
    cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_C_FLAGS="-std=gnu17" -DONION_USE_PAM=false -DONION_USE_PNG=false -DONION_USE_JPEG=false -DONION_USE_XML2=false -DONION_USE_SYSTEMD=false -DONION_USE_SQLITE3=false -DONION_USE_REDIS=false -DONION_USE_GC=false -DONION_USE_TESTS=false -DONION_EXAMPLES=false -DONION_USE_BINDINGS_CPP=false ..
    make
    sudo make install
    sudo ldconfig
    )     >& ${project_logfile}
    rc=$?
    [[ ${onion_patched} == "yes" ]] && ( cd ${project_subdir} && git apply --reverse ${ONION_WD_PATCH} ) > /dev/null 2>&1
    if [[ ${rc} -ne 0 ]]; then
         wd_logger 1 "ERROR: compile of '${project_subdir}' returned ${rc}:\n$( < ${project_logfile} )"
         exit 1
     fi
    local lib_after; lib_after=$( md5sum $(readlink -f /usr/local/lib/libonion.so.0 2>/dev/null) 2>/dev/null | cut -d' ' -f1 )
    if [[ -n ${lib_before} && ${lib_after} != "${lib_before}" ]]; then
        local unit
        for unit in $( systemctl list-units 'ka9q-web@*.service' --state=active --no-legend --plain 2>/dev/null | awk '{print $1}' ); do
            sudo systemctl restart "${unit}" && wd_logger 1 "Restarted ${unit} so it loads the new libonion"
        done
        ### A ka9q-web WD started itself (KA9Q_WEB_SYSTEMD!=yes) is started again by ka9q_web_service_daemon() in 5 s
        [[ ${KA9Q_WEB_SYSTEMD-no} == "yes" ]] || pkill -x -u "$(id -un)" ka9q-web
    fi
     wd_logger 2 "Done"
    return 0
}

function build_ka9q_web() {
    local project_subdir=$1
    local project_logfile="${project_subdir}_build.log"

    wd_logger 2 "Building ${project_subdir}"
    (
    cd  ${project_subdir}
    make
    sudo make install
    ) >&  ${project_logfile}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: compile of 'ka9q-web' returned ${rc}:\n$(< ${project_logfile})"
        exit 1
    fi
    wd_logger 2 "Done"
    return 0
}

function install_github_project() {
    local project_subdir="$1"
    local project_commit_check="$2"    ## yes by default, but can be defined in WD.conf
    local project_run"$3"              ## yes by default, but can be defined in WD.conf
    local project_build_function="$4"
    local project_libs="${5//,/ }"
    local project_url="$6"
    local project_sha="$7"

    local rc

    wd_logger 2 "In subdir '${project_subdir}' install libs '${project_libs}' and then ensure installation of '${project_url}' with commit COMMIT '${project_sha}'"

    if [[ ${project_libs} != "NONE" ]] && ! install_dpkg_list ${project_libs}; then
        wd_logger 1 "ERROR: 'install_dpkg_list ${project_libs}' => $?"
        return 1
    fi
    wd_logger 2 "Packages required by this service have been checked and installed if needed"

    if [[ -d  ${project_subdir} ]]; then
        wd_logger 2 "An existing project needs to be checked"
        ( cd ${project_subdir}; git remote -v | grep -q "${project_url}" )   ### Run in a subshell which returnes the status returned by grep
        rc=$? ; if (( rc )); then
            echo wd_logger 1 "The clone of ${project_subdir} doesn't come from the configured ' ${project_url}', so delete the '${project_subdir}' directory so it will be re-cloned"
            rm -rf ${project_subdir}
        fi
    else
         wd_logger 1 "There is no existing project sub-dir which needs to be checked"
    fi

    if [[ ! -d ${project_subdir} ]]; then
        wd_logger 1 "Subdir ${project_subdir} does not exist, so 'git clone ${project_url}'"
        git clone ${project_url} >& git.log
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'git clone ${project_url} >& git.log' =>  ${rc}:\n$(< git.log)"
            exit 1
        fi
        wd_logger 1 "Successful 'git clone ${project_url}'"
    fi

    case ${project_commit_check} in
        no)
            wd_logger 1 "Skipping commit check for project '${project_subdir}'"
            ;;
        yes|main|master)
            local pull_commit_target=${project_sha}
            if [[ ${project_commit_check} != "yes" ]]; then
                 pull_commit_target=${project_commit_check}
                 wd_logger 2 "Project '${project_subdir}' has been configured to load the latest ${pull_commit_target} branch commit"
            fi
            local project_real_path=$( realpath  ${project_subdir} )
            ### A pin can move to another repository (ftlib-pskreporter moved from pjsg's to a fork carrying --snr on
            ### 2026-10-18): pull_commit fetches from 'origin', so point an existing clone's origin at the project's URL
            local project_origin_url=$( git -C ${project_real_path} remote get-url origin 2> /dev/null )
            if [[ -n "${project_url}" && "${project_origin_url}" != "${project_url}" ]]; then
                wd_logger 1 "${project_subdir}'s origin is '${project_origin_url}', not '${project_url}', so pointing it there"
                git -C ${project_real_path} remote set-url origin ${project_url}
            fi
            wd_logger 2 "Ensure the correct COMMIT is installed by running 'pull_commit ${project_real_path} ${project_sha}'"
            pull_commit ${project_real_path} ${pull_commit_target}
            rc=$? ; if (( rc == 0 )); then
                wd_logger 2 "The ${project_subdir} software was current"
            elif (( rc == 1 )); then
                wd_logger 1 "KA9Q software was updated, so compile and install it"
            else
                wd_logger 1 "ERROR: git could not update KA9Q software"
                return 1
            fi
            ;;
        *)
            wd_logger 1 "ERROR: ${project_commit_check}=${project_commit_check}"
            exit 1
            ;;
    esac

    wd_logger 2 "Run ${project_build_function}() in ${project_subdir}"
    local build_rc
    ${project_build_function} ${project_subdir}
    build_rc=$?
    if (( build_rc == 0 )); then
        wd_logger 2 "Success: '${project_build_function} ${project_subdir}' => 0"
        return 0
    fi
    wd_logger 1 "ERROR: ${project_build_function} ${project_subdir} => ${build_rc}"     ### used to print $? of the wd_logger call before it, i.e. always 0
    return 1
}

### 7/3/25 - RR: Wayne is enhancing KA9Q-web for Glenn N6GN to add ITU noise level plots and other reference information to the spectrum display
###              To enable insallation of that enhanced -web, add this one line to wsprdaemon.conf: 
###   N6GN_WEB_MODE="yes"
if [[ ${N6GN_WEB_MODE-no} == "yes" ]] ; then
    KA9Q_RADIO_COMMIT_CHECK="main"
    KA9Q_FT8_COMMIT_CHECK="master"
    PSK_UPLOADER_COMMIT_CHECK="main"
    ONION_COMMIT_CHECK="master"
    KA9Q_WEB_PROJECT_NAME="ka9q-web1"
    KA9Q_WEB_COMMIT_CHECK="main"
    KA9Q_WEB_GIT_URL="https://github.com/wa2n-code/ka9q-web1"
fi

### ka9q-web comes from rrobinett/ka9q-web 6a703a37 (branch mode-cmd-data-dest) until upstream has both fixes:
###   4084060a (Michael, wa2n-code/ka9q-web#12): name an audio destination when creating the channel.  ka9q-radio 9c2e3ce9
###            (2026-08-07) dropped radiod's default data group, so with no 'data =' in [global] browsers heard silence.
###   6a703a37: send that destination with every mode command too.  The pinned ka9q-radio 6a4fe1bf re-resolves the data
###            name on every PRESET (fixed upstream in 1c213f62), which otherwise reset it to 0.0.0.0 or to [global]'s group.
### Listen-tested 2026-11-23 on ON5KQ (no 'data =') and OE3GBB (data = hf-data.local).  Flip back to wa2n-code once merged;
### install_github_project() re-clones a ka9q-web whose origin differs from the URL listed here.
### The GITHUB_PROJECTS_LIST[] entries define additional Linux services which may be installed and started by WD.  Each line has the form:
### "~/wsprdaemon/<SUBDIR> check_git_commit[yes/no]  start_service_after_installation[yes/no] service_specific_bash_installation_function_name  linux_libraries_needed_list(comma-seperated)   git_url   git_commit_wanted   
declare GITHUB_PROJECTS_LIST=(
    "ka9q-radio                         ${KA9Q_RADIO_COMMIT_CHECK-yes}   ${KA9Q_WEB_ENABLED-yes}     build_ka9q_radio    ${KA9Q_RADIO_LIBS_NEEDED// /,}  ${KA9Q_RADIO_GIT_URL-https://github.com/ka9q/ka9q-radio.git}             ${KA9Q_RADIO_COMMIT-6a4fe1bfb2a1d3d86b793a9bdd8c29671c84122f}"
    "ft8_lib                            ${KA9Q_FT8_COMMIT_CHECK-yes}     ${KA9Q_FT8_ENABLED-yes}     build_ka9q_ft8      NONE                            ${KA9Q_FT8_GIT_URL-https://github.com/ka9q/ft8_lib.git}                    ${KA9Q_FT8_COMMIT-6069815dcccac8f8446b0d55f5a27d6fb388cb70}"
    "ftlib-pskreporter                  ${PSK_UPLOADER_COMMIT_CHECK-yes} ${PSK_UPLOADER_ENABLED-yes} build_psk_uploader  NONE                            ${PSK_UPLOADER_GIT_URL-https://github.com/rrobinett/ftlib-pskreporter.git}  ${PSK_UPLOADER_COMMIT-9083828a3466c9c2b3832336ea50d5d13dfbf6bc}"
    "onion                              ${ONION_COMMIT_CHECK-yes}        ${ONION_ENABLED-yes}        build_onion         ${ONION_LIBS_NEEDED// /,}       ${ONION_GIT_URL-https://github.com/davidmoreno/onion}                         ${ONION_COMMIT-de8ea938342b36c28024fd8393ebc27b8442a161}"
    "${KA9Q_WEB_PROJECT_NAME-ka9q-web}  ${KA9Q_WEB_COMMIT_CHECK-yes}     ${KA9Q_WEB_ENABLED-yes}     build_ka9q_web      NONE                            ${KA9Q_WEB_GIT_URL-https://github.com/rrobinett/ka9q-web}                  ${KA9Q_WEB_COMMIT-6a703a377c26f8f3fa0516f9b506ee1983f5f2ef}"
)
###
### A site that runs radiod outside WD's control (KA9Q_RUNS_ONLY_REMOTELY=yes) skips the ka9q-radio build, but WD's
### recorder IS a ka9q-radio program: wd-record with --wd_mode / --jt / -L.  N8GA-TC-2 (2026-09-06) still had the
### February 2025 wd-record ("invalid option -- 'W'") after upgrading to WD 3.4.6 and recorded nothing, with no hint
### why beyond the recorder's own log.  So when the installed wd-record does not know --wd_mode, build just that
### program from the pinned ka9q-radio commit and install it.  radiod itself is left alone.
function wd_ensure_wd_record() {
    local cmd=/usr/local/bin/wd-record          ### where 'make install' puts it, and what $(which wd-record) finds next time
    if [[ -x ${cmd} ]] && ${cmd} -h 2>&1 | grep -q -- "--wd_mode" ; then
        wd_logger 2 "${cmd} supports --wd_mode, so it is current enough"
        return 0
    fi
    ### The pinned commit and git URL come from the ka9q-radio entry of GITHUB_PROJECTS_LIST
    local entry=( ${GITHUB_PROJECTS_LIST[0]} )
    local git_url=${entry[5]} commit=${entry[6]}
    wd_logger 2 "${cmd} is missing or too old for WD (no --wd_mode), so building wd-record from ka9q-radio ${commit}"

    if [[ ! -d ${KA9Q_RADIO_ROOT_DIR}/.git ]]; then
        git clone -q "${git_url}" "${KA9Q_RADIO_ROOT_DIR}" > /dev/null 2>&1 || { wd_logger 1 "ERROR: 'git clone ${git_url}' failed, so WD has no usable wd-record and cannot record"; return 1; }
    fi
    ( cd "${KA9Q_RADIO_ROOT_DIR}" && git fetch -q origin > /dev/null 2>&1 ; git checkout -q --force "${commit}" ) || { wd_logger 1 "ERROR: 'git checkout ${commit}' failed in ${KA9Q_RADIO_ROOT_DIR}, so WD cannot build wd-record"; return 1; }

    ### The top-level Makefile recurses into src/, where the wd-record rule lives; a stale top-level 'wd-record' left by
    ### an older ka9q-radio would make 'make wd-record' say "up to date" and rebuild nothing.
    local make_args=( ${KA9Q_RADIO_DISABLE_MAKE_ARGS-ENABLE_BLADERF=0 ENABLE_FOBOS=0 ENABLE_HYDRASDR=0} )
    local build_log=${WSPRDAEMON_ROOT_DIR}/wd-record_build.log
    local built=""
    rm -f "${KA9Q_RADIO_ROOT_DIR}/wd-record" "${KA9Q_RADIO_ROOT_DIR}/wd-record.o" "${KA9Q_RADIO_ROOT_DIR}/wd-record.d"
    if [[ -f ${KA9Q_RADIO_ROOT_DIR}/src/Makefile ]] && make -C "${KA9Q_RADIO_ROOT_DIR}/src" "${make_args[@]}" wd-record > "${build_log}" 2>&1 ; then
        built=${KA9Q_RADIO_ROOT_DIR}/src/wd-record
    elif make -C "${KA9Q_RADIO_ROOT_DIR}" "${make_args[@]}" wd-record >> "${build_log}" 2>&1 && [[ -x ${KA9Q_RADIO_ROOT_DIR}/wd-record ]]; then
        built=${KA9Q_RADIO_ROOT_DIR}/wd-record
    fi
    if [[ -z ${built} ]]; then
        wd_logger 1 "ERROR: could not build wd-record from ka9q-radio ${commit}, so WD cannot record.  See ${build_log}:\n$(tail -n 5 "${build_log}")"
        return 1
    fi
    sudo install -m 755 "${built}" "${cmd}" || { wd_logger 1 "ERROR: 'install ${built} ${cmd}' failed"; return 1; }
    if ! ${cmd} -h 2>&1 | grep -q -- "--wd_mode" ; then
        wd_logger 1 "ERROR: the freshly built ${cmd} still does not report --wd_mode, so WD cannot record"
        return 1
    fi
    KA9Q_RADIO_WD_RECORD_CMD=${cmd}
    KA9Q_RADIO_PCMRECORD_CMD=${cmd}
    wd_logger 2 "Installed ${cmd} built from ka9q-radio ${commit}"
    return 0
}

### Serials (upper case) of the programmed RX888s (04b4:00f1) on the USB bus, space separated
function wd_rx888_serials_present() {
    local d
    for d in /sys/bus/usb/devices/*/; do
        [[ -f ${d}/idVendor && $(< ${d}/idVendor) == "04b4" && $(< ${d}/idProduct) == "00f1" ]] || continue
        echo -n "$(tr -d '\n' < ${d}/serial 2>/dev/null | tr '[:lower:]' '[:upper:]') "
    done
}

### One line per RX888 on the USB bus, and an ERROR for the two ways a plugged-in RX888 does not work:
###  - 04b4:00f3 "WestBridge" = FX3 bootloader, no firmware yet (the udev rule / rx888_boot should load it)
###  - on a 480 Mb/s link = a USB 2 port: the RX888mk2 needs SuperSpeed; on USB 2 the firmware loads, the
###    device fails 'set config' (error -71), drops back to the bootloader and the cycle repeats forever
###    (KX4AZ-T 2026-09-06: 296 firmware loads per hour, radio never usable)
function wd_rx888_usb_report() {
    local d pid serial speed
    for d in /sys/bus/usb/devices/*/; do
        [[ -f ${d}/idVendor && $(< ${d}/idVendor) == "04b4" ]] || continue
        pid=$(cat ${d}/idProduct); serial=$(cat ${d}/serial 2>/dev/null); speed=$(cat ${d}/speed 2>/dev/null); d=${d%/}
        if (( ${speed:-0} < 5000 )); then
            wd_logger 1 "ERROR: RX888 (usb ${d##*/devices/}, id 04b4:${pid}, serial '${serial}') is on a ${speed} Mb/s USB 2 port.  It needs a USB 3 (SuperSpeed, blue) port; on USB 2 its firmware load fails and repeats forever"
        elif [[ ${pid} == "00f3" ]]; then
            wd_logger 1 "WARNING: RX888 at usb ${d##*/devices/} is in FX3 bootloader mode (04b4:00f3, no firmware loaded yet); if it stays that way run: sudo udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=04b4 --attr-match=idProduct=00f3"
        else
            wd_logger 2 "RX888 serial ${serial} at usb ${d##*/devices/} (${speed} Mb/s)"
        fi
    done
    return 0
}

function ka9q-services-setup() {
    local rc

    ## Check for the global variable KA9Q_RUNS_ONLY_REMOTELY which defaults to "no", but can be defined differently in wsprdaemon.conf
     if [[ -z "${KA9Q_RUNS_ONLY_REMOTELY-}" ]]; then
         wd_logger 2 "KA9Q_RUNS_ONLY_REMOTELY is not defined, so set it to its default value 'no'"
         KA9Q_RUNS_ONLY_REMOTELY="no"
     else
         local  ka9q_runs_only_remotely="${KA9Q_RUNS_ONLY_REMOTELY,,}"     ### force it to lower case
         if [[ "${ka9q_runs_only_remotely:0:1}" == "y" ]]; then
             wd_logger 2 "KA9Q_RUNS_ONLY_REMOTELY is set to '${KA9Q_RUNS_ONLY_REMOTELY}' which starts with 'y' so ensure that it is set to 'yes'"
             KA9Q_RUNS_ONLY_REMOTELY="yes"
         else
             wd_logger 2 "KA9Q_RUNS_ONLY_REMOTELY is set to '${KA9Q_RUNS_ONLY_REMOTELY}' which doesn't start with 'y', so change it to 'no'"
             KA9Q_RUNS_ONLY_REMOTELY="no"
         fi
     fi

    if [[ "${KA9Q_RUNS_ONLY_REMOTELY}" == "yes" ]]; then
        wd_logger 2 "Skipping KA9Q setup since KA9Q_RUNS_ONLY_REMOTELY='yes', but WD's recorder still has to be current"
        wd_ensure_wd_record
        return 0
    fi
    wd_logger 2 "Starting in ${PWD} and checking on ${#GITHUB_PROJECTS_LIST[@]} github projects"
 
    local index
    for (( index=0; index < ${#GITHUB_PROJECTS_LIST[@]}; ++index))  ; do
        local project_info="${GITHUB_PROJECTS_LIST[index]}"
        local project_info_list=( ${project_info} )
        local project_enabled="${project_info_list[2]}"
	
        if [[ ${project_enabled} != "yes" ]]; then
            wd_logger 1 "Project '${project_info_list[0]}' is disabled, so don't install and start it"
        elif [[ "${KA9Q_RUNS_ONLY_REMOTELY}" == "yes" && "${project_info_list[0]}" != "ka9q-radio" ]]; then
            wd_logger 1 "Skipping installation of the '${project_info}' service since KA9Q_RUNS_ONLY_REMOTELY='${KA9Q_RUNS_ONLY_REMOTELY}' is defined"   
        else
            wd_logger 2 "Setup project '${project_info}'"
            if ! install_github_project ${project_info} ; then
                if [[ ${project_info_list[0]} == "ka9q-radio" && -x /usr/local/sbin/radiod ]]; then
                    ### Do not take the site off the air over a failed update: the radiod already installed kept it
                    ### running until now (N8UR-BL-1, 2026-09-06: a failed 'git checkout' of a new pin exited WD here
                    ### with radiod already stopped by wd-killall).
                    wd_logger 1 "ERROR: 'install_github_project ${project_info_list[0]}' failed, so continuing with the radiod already installed ($(ls -l --time-style=long-iso /usr/local/sbin/radiod | awk '{print $6}'))"
                    ### The install path is what normally (re)starts radiod, so do that here or the site stays silent
                    local _inst _serial _refusal
                    for _inst in $( wd_local_radiod_instances ); do      ### every local radiod, not just KA9Q_CONF_NAME's
                        systemctl is-active --quiet "radiod@${_inst}" && continue
                        _refusal=$( wd_local_radiod_refusal "${_inst}" )
                        if [[ -n ${_refusal} ]]; then
                            wd_logger 1 "ERROR: not starting radiod@${_inst}: ${_refusal}"
                            continue
                        fi
                        ### Not if its RX888 is not on the bus: radiod would exit 66 at once (wd-usb-power.sh already tried a power cycle)
                        _serial=$( wd_usb_power_serial_of_instance "${_inst}" )
                        if [[ -n ${_serial} ]] && ! wd_usb_power_dev_of_serial "${_serial}" > /dev/null ; then
                            wd_logger 1 "ERROR: not starting radiod@${_inst}: its RX888 ${_serial} is not on the USB bus"
                            continue
                        fi
                        sudo systemctl start "radiod@${_inst}" 2>/dev/null || wd_logger 1 "ERROR: 'systemctl start radiod@${_inst}' failed: $(systemctl status radiod@${_inst} --no-pager -n 2 2>&1 | tail -n 2)"
                    done
                else
                    wd_logger 1 "ERROR: 'install_github_project ${project_info_list[0]}' => $?"
                    exit 1
                fi
            fi
        fi
    done
    wd_logger 2 "Done and exiting"

   return 0
}

###
function ka9q-setup() {    
    wd_logger 2 "Starting in ${PWD}"
    #
    ### These services have been depricated by KA9A, so even if no KA9Q receviers are currently defined stop and disable them
    local legacy_ft_services_list=( ft4-decoded ft8-decoded )
    local legacy_service
    for legacy_service in ${legacy_ft_services_list[@]} ; do
        local full_legacy_service="${legacy_service}.service"
        if sudo systemctl is-active --quiet ${full_legacy_service} ; then
            wd_logger 1 "Stopping the active legacy service ${full_legacy_service}"
            sudo systemctl stop ${full_legacy_service}
        fi
        if systemctl list-unit-files | awk -v svc="${full_legacy_service}" '$1 == svc && $2 == "enabled"' | grep -q .; then
            wd_logger 2 "Disabling the legacy service ${full_legacy_service}"
            sudo systemctl disable ${full_legacy_service}
            sudo systemctl daemon-reload
        fi
    done

    local active_receivers
    get_list_of_active_real_receivers "active_receivers"
    local has_ka9q="no"
    [[ "${active_receivers}" =~ KA9Q ]] && has_ka9q="yes"

    ### CPU tuning runs for EVERY host, before the KA9Q gate below.  It used to sit at the end of
    ### this function, so a Kiwi-only site returned above it and never ran it at all: PD0OHW-1 had
    ### no cpu-tuning.log, no wd-cpu-freq.service and no way to cap its clocks, and the 1.4 GHz its
    ### own CPU_CORE_KHZ asked for survived only because WD 3.0.9 had written it before the upgrade
    ### and frequencies persist until reboot.  One power cycle would have lost it silently.
    ### The decoders are the part every site has; radiod is the part only some sites have.
    if [[ ${has_ka9q} == "yes" ]]; then
        ### Report the radiod CPU/cache/IRQ layout every start and apply it unless WD_CPU_TUNING="no"
        ### Boot-ordering: ka9q-services-setup (below) is what STARTS radiod on a radiod@ host, so on the
        ### first WD start after a reboot radiod is not running yet when wd_cpu_tuning runs.  Its unit
        ### discovery (systemctl, then the running radiod's cgroup) then finds nothing, wd-cpu-apply
        ### refuses ("found no radiod@ ... unit to pin"), and radiod comes up UNPINNED until a later run.
        ### When this is a pure radiod@ host (WD manages the start) and radiod is not up yet, hand the
        ### planner the configured instance name(s) via RADIOD_NAMES so the drop-ins are written BEFORE
        ### radiod starts and it comes up pinned.  Never do this on a ka9q-radio@ (udev-autostart) host:
        ### there the unit is ka9q-radio@<serial>, not radiod@<confname>, and radiod is already up anyway.
        ### Skipped when the operator set RADIOD_NAMES themselves, or when radiod is already running.
        local _radiod_hint_set="no"
        if [[ -z "${RADIOD_NAMES:-}" ]] \
            && ! pgrep -x radiod >/dev/null 2>&1 \
            && ! systemctl list-units 'ka9q-radio@*.service' --all --no-legend 2>/dev/null | grep -q . ; then
            local _conf_dir="${KA9Q_RADIOD_CONF_DIR:-/etc/radio}" _c _n _hint=""
            for _c in "${_conf_dir}"/radiod@*.conf ; do
                [[ -f ${_c} ]] || continue
                _n=${_c##*/radiod@}; _n=${_n%.conf}
                _hint+="${_n} "
            done
            if [[ -n ${_hint} ]]; then
                export RADIOD_NAMES="${_hint% }"
                _radiod_hint_set="yes"
                wd_cpu_tuning_log 1 "CPU tuning: radiod not started yet (boot); hinting planner with configured instance(s) '${RADIOD_NAMES}' so the layout is written before radiod starts"
            fi
        fi
        wd_cpu_tuning
        [[ ${_radiod_hint_set} == "yes" ]] && unset RADIOD_NAMES
    else
        ### No radiod anywhere on this host.  Say so explicitly rather than letting the planner
        ### discover nothing and invent a placeholder instance: that would reserve a physical core
        ### for a radiod that does not exist and fence the decoders out of it.  RADIOD_INSTANCES=0
        ### means every core is a decoder core and the clock ceiling is the only thing to apply.
        export RADIOD_INSTANCES=0
        wd_cpu_tuning
        unset RADIOD_INSTANCES
    fi

    if [[ ${has_ka9q} == "no" ]]; then
        wd_logger 2 "There are no KA9Q receivers in the conf file, so skip KA9Q setup"
        return 0
    fi
    wd_logger 2 "There are KA9Q receivers in the conf file, so set up KA9Q"
 
    sudo systemctl start set_lo_multicast

    ka9q-services-setup
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: ka9q-services-setup() => ${rc}"
    else
        wd_logger 2 "All ka9q services are installed"
    fi

    return ${rc}
}
### Not while WD is stopping (wsprdaemon.sh -Z/-z, WD_STOPPING): see wsprdaemon.sh
if [[ ${WD_STOPPING-no} != "yes" ]]; then
    ka9q-setup
fi
