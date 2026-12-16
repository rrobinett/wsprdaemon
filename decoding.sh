#!/bin/bash 

############## Decoding ################################################
### For each real receiver/band there is one decode daemon and one recording daemon
### Waits for a new wav file then decodes and posts it to all of the posting client


declare -r DECODING_CLIENTS_SUBDIR="decoding_clients.d"     ### Each decoding daemon will create its own subdir where it will copy YYMMDD_HHMM_wspr_spots.txt
declare MAX_ALL_WSPR_SIZE=200000                            ### Delete the ALL_WSPR.TXT file once it reaches this size..  Stops wsprdaemon from filling ${WSPRDAEMON_TMP_DIR}/..
declare FFT_WINDOW_CMD=${WSPRDAEMON_ROOT_DIR}/wav_window.py

declare C2_FFT_ENABLED="yes"          ### If "yes", then use the c2 file produced by wsprd to calculate FFT noise levels
declare C2_FFT_CMD=${WSPRDAEMON_ROOT_DIR}/c2_noise.py

### Default per-band KA9Q/RX888 noise calibration.  The sox noise calibration was derived for a KiwiSDR and is not
### calibrated for the RX888 chain, so KA9Q noise over-reads by a band-dependent ~5-10 dB.  These offsets (dRMS, dC2 =
### KIWI - KA9Q) were re-measured at IO90hw/G3ZIL (2026-07-10) with a G3ZIL noise source split to the RX888 and a
### co-located KiwiSDR, referenced to a Rigol DSA815 as ground truth (10 cycles; refines the earlier AI6VN values), and make
### RX888-only sites report noise levels that match the calibrated Kiwi ground truth.  Applied by default (KA9Q_USE_BAND_CAL);
### a site with its own co-located Kiwi measurements can override KA9Q_USE_BAND_CAL / KA9Q_RMS_CAL_OFFSET / KA9Q_C2_CAL_OFFSET
### in wsprdaemon.conf.  2200/630 use the 160m value (RX888 RF amp is impaired at LF); 8m/6m use the 10m value (Kiwi/Rigol can't reach 40/50 MHz).
declare -p KA9Q_RMS_CAL_OFFSET &>/dev/null || declare -A KA9Q_RMS_CAL_OFFSET=( [2200]=-9.9 [630]=-9.9 [160]=-9.9 [80]=-9.8 [80eu]=-9.8 [60]=-9.4 [60eu]=-9.7 [40]=-9.4 [30]=-9.1 [22]=-8.8 [20]=-9.0 [17]=-8.4 [15]=-7.5 [12]=-5.9 [10]=-7.6 [8]=-7.6 [6]=-7.6 )
declare -p KA9Q_C2_CAL_OFFSET  &>/dev/null || declare -A KA9Q_C2_CAL_OFFSET=(  [2200]=-7.3  [630]=-7.3  [160]=-7.3  [80]=-7.1 [80eu]=-7.1 [60]=-6.7 [60eu]=-7.1 [40]=-6.7 [30]=-6.5 [22]=-6.2 [20]=-6.4 [17]=-5.8 [15]=-4.9 [12]=-3.2 [10]=-4.9 [8]=-4.9 [6]=-4.9 )

function get_decode_mode_list() {
    local modes_variable_to_return=$1
    local receiver_modes_arg=$2
    local receiver_band=$3
    local temp_receiver_modes
    local rc

    temp_receiver_modes=${receiver_modes_arg}
    if [[ ${receiver_modes_arg} == "DEFAULT" ]]; then
        ### Translate DEFAULT mode to a list of modes for this band
        local default_modes=""
        get_default_modes_for_band  default_modes ${receiver_band}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'get_default_modes_for_band default_modes ${receiver_band}' =>  ${rc}" 
            sleep 1
            return ${rc}
        fi
        wd_logger 1 "Translated decode mode '${receiver_modes_arg}' to '${default_modes}'"
        temp_receiver_modes=${default_modes}
    fi
    ### Validate the mode list
    is_valid_mode_list  ${temp_receiver_modes}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'is_valid_mode_list  ${temp_receiver_modes}' => ${rc}" 
        return 1
    fi
    wd_logger 2 "Returning modes ${temp_receiver_modes}"
    eval ${modes_variable_to_return}=${temp_receiver_modes}
    return 0
}


##########
function get_af_db() {
    local return_variable_name=$1
    local local real_receiver_name=$2                ### 'real' as opposed to 'merged' receiver
    local real_receiver_rx_band=$3
    local default_value

    local af_info_field="$(get_receiver_af_list_from_name ${real_receiver_name})"
    if [[ -z "${af_info_field}" ]]; then
        wd_logger 2 "Found no AF field for receiver ${real_receiver_name}, so return AF=0"
        eval ${return_variable_name}=0
        return 0
    fi
    local af_info_list=(${af_info_field//,/ })
    wd_logger 1 "af_info_list= '${af_info_list[*]}'"
    for element in ${af_info_list[@]}; do
        local fields=(${element//:/ })
        if [[ ${fields[0]} == "DEFAULT" ]]; then
            default_value=${fields[1]}
            wd_logger 1 "Found default value ${default_value}"
        elif [[ ${fields[0]} == ${real_receiver_rx_band} ]]; then
            if (( ${#fields[@]} < 2 )); then
                 wd_logger 1 "ERROR: The the AF gain for receiver ${real_receiver_name}, band ${real_receiver_rx_band} is missing on the receive config file line, so default to 0"
                 eval ${return_variable_name}=0
             else
                 wd_logger 1 "Found AF value ${fields[1]} for receiver ${real_receiver_name}, band ${real_receiver_rx_band}"
                 eval ${return_variable_name}=${fields[1]}
            fi
            return 0
        fi
    done
    if [[ -z "${default_value-}" ]]; then
        wd_logger 1 "ERROR:  can't find af value for receiver ${real_receiver_name}, band ${real_receiver_rx_band}, AND there is no DEFAULT.  So return 0"
        default_value=0
    else
        wd_logger 1 "Returning default value ${default_value} for receiver ${real_receiver_name}, band ${real_receiver_rx_band}"
    fi
    eval ${return_variable_name}=${default_value}
    return 0
}

function calculate_nl_adjustments() {
    local return_rms_corrections_variable_name=$1
    local return_fft_corrections_variable_name=$2
    local receiver_band=$3
    wd_logger 1 "ARGS: return_rms_corrections_variable_name=${return_rms_corrections_variable_name}, return_fft_corrections_variable_name=${return_fft_corrections_variable_name}, receiver_band=${receiver_band}"

    local rc
    local wspr_band_freq_khz=$(get_wspr_band_freq_khz ${receiver_band})
    local wspr_band_freq_mhz=$(awk "BEGIN {printf \"%.6f\", $wspr_band_freq_khz / 1000}")
    local wspr_band_freq_hz=$(awk "BEGIN {printf \"%.0f\", $wspr_band_freq_khz * 1000}")
    wd_logger 1 "CALCS: wspr_band_freq_khz=${wspr_band_freq_khz}, wspr_band_freq_mhz=${wspr_band_freq_mhz}, wspr_band_freq_hz=${wspr_band_freq_hz}"

    if [[ -f ${WSPRDAEMON_ROOT_DIR}/noise_plot/noise_ca_vals.csv ]]; then
        wd_logger 1 "Loading cal_vals[] from '${WSPRDAEMON_ROOT_DIR}/noise_plot/noise_ca_vals.csv'"
        local cal_vals=($(sed -n '/^[0-9]/s/,/ /gp' ${WSPRDAEMON_ROOT_DIR}/noise_plot/noise_ca_vals.csv))
    else
        wd_logger 1 "No ${WSPRDAEMON_ROOT_DIR}/noise_plot/noise_ca_vals.csv, so use defaults"
    fi
    ### In each of these assignments, if cal_vals[] was not defined above from the file 'noise_ca_vals.csv', then use the default value.  e.g. cal_c2_correction will get the default value '-187.7
    local cal_nom_bw=${cal_vals[0]-320}        ### In this code I assume this is 320 hertz
    local cal_ne_bw=${cal_vals[1]-246}
    if (( cal_ne_bw == 0 )); then
        wd_logger 1 "ERROR: cal_ne_bw = 0, which is an invalid value.  So assign the default value of '246'"
        cal_ne_bw=246
    fi
    local cal_rms_offset=${cal_vals[2]--50.4}
    local cal_fft_offset=${cal_vals[3]--41.0}
    local cal_fft_band=${cal_vals[4]--13.9}
    local cal_threshold=${cal_vals[5]-13.1}
    local cal_c2_correction=${cal_vals[6]--187.7}

    local kiwi_amplitude_versus_frequency_correction=$(
    gawk -v f=$wspr_band_freq_mhz}{ -f - <<'EOF'
BEGIN {
    correction = -1 * (  \
        (2.2474 * (10 ^ -7) * (f ^ 6)) - \
        (2.1079 * (10 ^ -5) * (f ^ 5)) + \
        (7.1058 * (10 ^ -4) * (f ^ 4)) - \
        (1.1324 * (10 ^ -2) * (f ^ 3)) + \
        (1.0013 * (10 ^ -1) * (f ^ 2)) - \
        (3.7796 * (10 ^ -1) * f) - \
        (9.1509 * (10 ^ -1)) \
    ) 
    print correction 
}
EOF
)
    wd_logger 1 "Calculated kiwi_amplitude_versus_frequency_correction=${kiwi_amplitude_versus_frequency_correction}"

    if awk -v f="$wspr_band_freq_mhz" 'BEGIN { exit !(f > 30) }'; then
        # Don't adjust Kiwi's amplitude frequency correction when fed by transverter
        kiwi_amplitude_versus_frequency_correction=0
        wd_logger 1 "Don't make a correcction since wspr_band_freq_mhz=${wspr_band_freq_mhz} > 30"
    fi

    local antenna_factor_adjust
    get_af_db antenna_factor_adjust ${receiver_name} ${receiver_band}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't find AF for ${receiver_name} ${receiver_band}"
        exit 1
    fi
    wd_logger 1 "Got AF = ${antenna_factor_adjust} for ${receiver_name} ${receiver_band}"

    local rx_khz_offset=$(get_receiver_khz_offset_list_from_name ${receiver_name})
    wd_logger 1  "local total_correction_db=\$(bc <<< 'scale = 10; ${kiwi_amplitude_versus_frequency_correction} + ${antenna_factor_adjust})'" 
    local total_correction_db=$(awk -v a="$kiwi_amplitude_versus_frequency_correction" -v b="$antenna_factor_adjust" 'BEGIN { printf "%.10f\n", a + b }')

    local calculated_rms_nl_adjust=$(awk -v r="$cal_rms_offset" -v ne="$cal_ne_bw" -v t="$total_correction_db" 'BEGIN { var = (r + (10 * (log(1/ne) / log(10))) + t); printf "%.2f\n", var/1.0 }')
    wd_logger 1 "calculated_rms_nl_adjust=\$(bc -l <<< \"var=(${cal_rms_offset} + (10 * (l( 1 / ${cal_ne_bw}) / l(10) ) ) + ${total_correction_db}); scale=2; var/1.0\" )"
    eval ${return_rms_corrections_variable_name}=${calculated_rms_nl_adjust}

    ## G3ZIL implementation of algorithm using the c2 file by Christoph Mayer
    local calculated_fft_nl_adjust=$(awk -v c="$cal_c2_correction" -v t="$total_correction_db" 'BEGIN { var = c + t; printf "%.2f\n", (var * 100)/100 }')
    wd_logger 1 "calculated_fft_nl_adjust = ${calculated_fft_nl_adjust} from calculated_fft_nl_adjust=\$(bc <<< \"scale = 2;var=${cal_c2_correction};var+=${total_correction_db}; (var * 100)/100\")"
    eval ${return_fft_corrections_variable_name}="'${calculated_fft_nl_adjust}'"
}

declare WAV_SAMPLES_LIST=(
    "${SIGNAL_LEVEL_PRE_TX_SEC} ${SIGNAL_LEVEL_PRE_TX_LEN}"
    "${SIGNAL_LEVEL_TX_SEC} ${SIGNAL_LEVEL_TX_LEN}"
    "${SIGNAL_LEVEL_POST_TX_SEC} ${SIGNAL_LEVEL_POST_TX_LEN}"
)

### Record an error line to the log file if the wav file contains audio samples which exceed these levels
declare WAV_MIN_LEVEL=${WAV_MIN_LEVEL--1.0}
declare WAV_MAX_LEVEL=${WAV_MAX_LEVEL-1.0}

### wav_stats FILE [START LEN]: what 'sox FILE -n stats' prints, or for START LEN seconds of FILE what
### 'sox FILE -t wav - trim START LEN | sox - -n stats' prints.  bin/wd-wav-stats (see wd-setup.sh) prints the same, byte
### for byte on 16-bit files and from the samples in double precision on float ones, in ~1/3 the CPU; without it, sox.
function wav_stats() {
    if [[ ${WD_WAV_STATS-c} == "c" && -x ${WD_WAV_STATS_CMD-} ]]; then
        ${WD_WAV_STATS_CMD} "$@"
    elif (( $# == 1 )); then
        sox "$1" -n stats
    else
        sox "$1" -t wav - trim "$2" "$3" 2>/dev/null | sox - -n stats
    fi
}

function get_wav_levels() 
{
    local __return_levels_var=$1
    local wav_filename=$2
    local sample_start_sec=$3
    local sample_length_secs=$4
    local rms_adjust=$5

    if [[ ${sample_start_sec} == ${SIGNAL_LEVEL_PRE_TX_SEC} ]]; then
        ### This function is called three times for each wav file.  We only need to check the whole wav file once to determine the min/max values
        ### So execute this check only the first time
        ### To see if the AGC might need to change from its default 60, check to see if any samples in the whole wav  file closely approach the MAX or MIN sample values
        ### 'sox -n stats' output this information on seperate line:
        ###           DC offset 	Min level 	Max level 	Pk lev dB 	RMS lev dB 	RMS Pk dB 	RMS Tr dB 	Crest factor 	Flat factor 	Pk count 	Bit-depth 	Num samples 	Length s 	Scale max 	Window s
        ### Field #:  0                 1               2               3               4               5               6               7               8               9               10              11              12              13              14  
        ### Run 'man sox' and search for 'stats' to find a description of those statistic fields

        local full_wav_stats=$(wav_stats ${wav_filename} 2>&1)                                        ### sox -n stats prints those to stderr
        local full_wav_stats_list=( $(echo "${full_wav_stats}" | awk '{printf "%s\t", $NF }')  )      ### store them in an array

        if [[ ${#full_wav_stats_list[@]} -ne ${EXPECTED_SOX_STATS_FIELDS_COUNT-15} ]]; then
            wd_logger 1 "ERROR:  Got ${#full_wav_stats_list[@]} stats from 'sox -n stats', not the expected ${EXPECTED_SOX_STATS_FIELDS_COUNT-15} fields:\n${full_wav_stats}"
        else
            local full_wav_min_level=${full_wav_stats_list[1]}
            local full_wav_max_level=${full_wav_stats_list[2]}
            local full_wav_peak_level_count=${full_wav_stats_list[9]}
            local full_wav_bit_depth=${full_wav_stats_list[10]}
            local full_wav_len_secs=${full_wav_stats_list[12]}

            ### Min and Max level are floating point numbers and their absolute values are  less than or equal to 1.0000
            if [[ $( echo "${full_wav_min_level} <=  ${WAV_MIN_LEVEL}" | bc ) == "1"  || $( echo "${full_wav_max_level} >=  ${WAV_MAX_LEVEL}" | bc ) == "1"  ]] ; then
                wd_logger 1 "ERROR: ${full_wav_peak_level_count} full level (+/-1.0) samples detected in file ${wav_filename} of length=${full_wav_len_secs} seconds and with Bit-depth=${full_wav_bit_depth}: the min/max levels are: min=${full_wav_min_level}, max=${full_wav_max_level}"
            else
                wd_logger 2  "In file ${wav_filename} of length=${full_wav_len_secs} seconds and with Bit-depth=${full_wav_bit_depth}: the min/max levels are: min=${full_wav_min_level}, max=${full_wav_max_level}"
            fi
            ### Create a status file associated with this indsividual wav file from which the decoding daemon will extract wav overload information for the spots decoded from this wav file
            echo "WAV_stats: ${full_wav_min_level} ${full_wav_max_level} ${full_wav_peak_level_count}" > ${wav_filename}.stats

            ### Append these stats to a log file which can be searched by a yet-to-be-implemented 'wd-...' command
            local wav_status_file="${WAV_STATUS_LOG_FILE-wav_status.log}"
            touch ${wav_status_file}          ### In case it doesn't yet exist
            if grep -q "${wav_filename}" ${wav_status_file} ; then
                wd_logger 1 "ERROR: unexpectly found log line for wav file ${wav_filename} in ${wav_status_file}"
            else
                wd_logger 2 "Appending '${wav_filename}: ${full_wav_min_level} ${full_wav_max_level} ${full_wav_peak_level_count}' to the log file '${wav_status_file}'"
                echo "${wav_filename}:  ${full_wav_min_level}  ${full_wav_max_level}  ${full_wav_peak_level_count}" >> ${wav_status_file}
                truncate_file ${wav_status_file} 100000      ### Limit the size of this log file to 100 Kb
            fi
        fi
    fi

    local wav_levels_list=( $(wav_stats ${wav_filename} ${sample_start_sec} ${sample_length_secs} 2>&1 | awk '/dB/{print $(NF)}'))
    if [[ ${#wav_levels_list[@]} -ne 4 ]]; then
        wd_logger 1 "ERROR: found only ${#wav_levels_list[@]} dB lines, not the four expected dB lines from 'sox ${wav_filename} -t wav - trim ${sample_start_sec} ${sample_length_secs}'"
        return 1
    fi
    wd_logger 2 "Got sox dB values: '${wav_levels_list[*]}'"

    local return_line=""
    for db_val in ${wav_levels_list[@]}; do
        local adjusted_val=$(bc <<< "scale = 2; (${db_val} + ${rms_adjust})/1")           ### '/1' forces bc to use the scale = 2 setting
        return_line="${return_line} ${adjusted_val}"
    done
    wd_logger 2 "Returning adjusted dB values: '${return_line}'"
    eval ${__return_levels_var}=\"${return_line}\"
    return 0
}

declare WAV_SECOND_RANGE=${WAV_SECOND_RANGE-10}         ### wav files of +/- this number of seconds are deemed OK for wsprd to decode

declare TARGET_RAW_WAV_SECONDS=60
declare MIN_VALID_RAW_WAV_SECONDS=${MIN_VALID_RAW_WAV_SECONDS-$(( ${TARGET_RAW_WAV_SECONDS} - ${WAV_SECOND_RANGE} )) }
declare MAX_VALID_RAW_WAV_SECONDS=${MAX_VALID_RAW_WAV_SECONDS-$(( ${TARGET_RAW_WAV_SECONDS} + ${WAV_SECOND_RANGE} )) }

declare TARGET_WSPR_WAV_SECONDS=120
declare MIN_VALID_WSPR_WAV_SECONDS=${MIN_VALID_WSPR_WAV_SECONDS-$(( ${TARGET_WSPR_WAV_SECONDS} - ${WAV_SECOND_RANGE} )) }
declare MAX_VALID_WSPR_WAV_SECONDS=${MAX_VALID_WSPR_WAV_SECONDS-$(( ${TARGET_WSPR_WAV_SECONDS} + ${WAV_SECOND_RANGE} )) }

### How long is this wav file, in seconds?
###
### This used to be 'sox FILE -n stats', which DECODES every sample to produce fifteen statistics of which
### exactly one, Length, was kept.  That is affordable on a 12 kHz WSPR file and ruinous on the 60 second
### 16 kHz stereo 32-bit-float IQ files a GRAPE/PSWS site records: measured at KI4AFE 2026-09-14, one call
### cost 1.88 s of wall clock at 615% CPU -- about 11 CPU seconds -- and with seven WWV channels each
### validating a new file every minute it was most of the machine, starving the decoders it runs alongside.
###
### The length is in the file's own header, with one wrinkle which is presumably why sox was used: wd-record
### writes a STREAMING wav whose data chunk size field stays 0 until the file is closed, so 'soxi -D' answers
### 0.000000 and is useless here.  The fmt chunk is complete though, so take the sample rate, channel count
### and sample width from it and recover the sample count from the file size:
###
###     secs = (file_bytes - bytes_before_the_audio) / (rate * channels * (bits / 8))
###
### Verified against 'sox -n stats' at KI4AFE on complete WWV IQ files (60.000 vs 60.000) and on WSPR wav
### files.  A file still being written measures slightly differently from one instant to the next, which is
### true of the sox reading as well and is what the min/max bounds in is_valid_wav_file() are there to catch.
### Echo "<audio_bytes> <rate> <channels> <bits>" for a wav file, reading only its header and its size.
### Everything the length and sample-count probes need, in one place.
function wav_file_format_info()
{
    local wav_filename=$1
    local rate channels bits data_offset file_bytes

    rate=$(     soxi -r "${wav_filename}" 2>/dev/null )
    channels=$( soxi -c "${wav_filename}" 2>/dev/null )
    bits=$(     soxi -b "${wav_filename}" 2>/dev/null )
    if [[ ! ${rate} =~ ^[0-9]+$ || ! ${channels} =~ ^[0-9]+$ || ! ${bits} =~ ^[0-9]+$ ]] || (( rate == 0 || channels == 0 || bits == 0 )); then
        wd_logger 1 "ERROR: 'soxi' could not read the format of '${wav_filename}': rate='${rate}' channels='${channels}' bits='${bits}'"
        return 1
    fi
    ### The audio begins after the 'data' chunk's 4 byte id and its 4 byte size.  Search only the header, so
    ### that a 'data' which happens to occur in the samples of a long file can never be taken for the chunk.
    data_offset=$( head -c 65536 "${wav_filename}" 2>/dev/null | grep -a -b -o 'data' | head -n 1 | cut -d: -f1 )
    if [[ ! ${data_offset} =~ ^[0-9]+$ ]]; then
        wd_logger 1 "ERROR: '${wav_filename}' has no 'data' chunk in its first 64 KB, so it is not a wav file this can measure"
        return 1
    fi
    file_bytes=$( stat -c %s "${wav_filename}" 2>/dev/null )
    if [[ ! ${file_bytes} =~ ^[0-9]+$ ]]; then
        wd_logger 1 "ERROR: 'stat' could not size '${wav_filename}'"
        return 1
    fi
    local audio_bytes=$(( file_bytes - data_offset - 8 ))
    (( audio_bytes < 0 )) && audio_bytes=0
    echo "${audio_bytes} ${rate} ${channels} ${bits}"
    return 0
}

function wav_file_length_secs()
{
    local info_list
    info_list=( $( wav_file_format_info "$1" ) ) || return 1
    (( ${#info_list[@]} == 4 )) || return 1
    awk -v bytes="${info_list[0]}" -v rate="${info_list[1]}" -v channels="${info_list[2]}" -v bits="${info_list[3]}" \
        'BEGIN { printf "%.3f", bytes / (rate * channels * (bits / 8)) }'
    return 0
}

### How many samples does this wav file hold?  'sox FILE -n stat' reports this as "Samples read" at the
### cost of decoding the whole file; the header and the file size give the same integer for nothing.
### Like sox, this counts every channel: a 60 second 16000 sps stereo IQ file is 1920000, not 960000.
function wav_file_sample_count()
{
    local info_list
    info_list=( $( wav_file_format_info "$1" ) ) || return 1
    (( ${#info_list[@]} == 4 )) || return 1
    echo $(( ${info_list[0]} / ( ${info_list[3]} / 8 ) ))
    return 0
}

function is_valid_wav_file()
{
    local wav_filename=$1
    local min_valid_secs=$2
    local max_valid_secs=$3
    local rc

    if [[ ! -f ${wav_filename} ]]; then
        wd_logger 1 "ERROR: no wav file ${wav_filename}"
        return 1
    fi
    if [[ ! -s ${wav_filename} ]]; then
        wd_logger 1 "ERROR: zero length wav file ${wav_filename}"
        return 1
    fi
    local wav_length_float
    wav_length_float=$( wav_file_length_secs ${wav_filename} )
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't measure the length of wav file ${wav_filename}"
        return 1
    fi
    wd_logger 2 "'${wav_filename}' is ${wav_length_float} seconds long"
    local wav_length_secs=${wav_length_float/.*}
    if [[ ! ${wav_length_secs} =~ ^[0-9]+$ ]]; then
        wd_logger 1 "ERROR: measured an invalid length '${wav_length_float}' for wav file ${wav_filename}"
        return 1
    fi
    if (( ( wav_length_secs < min_valid_secs ) || ( wav_length_secs > max_valid_secs) )); then
        wd_logger 1 "ERROR: wav file ${wav_filename} is ${wav_length_secs} seconds long. valid min=${min_valid_secs}, valid max=${max_valid_secs}"
        return 1
    fi
    return 0
}
 
function get_rms_levels() 
{
    local __return_var_name=$1
    local __return_string_name=$2
    local wav_filename=$3
    local rms_adjust=$4
    local rc

    if ! is_valid_wav_file ${wav_filename} ${MIN_VALID_WSPR_WAV_SECONDS} ${MAX_VALID_WSPR_WAV_SECONDS} ; then
        rc=$?
        wd_logger 1 "ERROR: 'valid_wav_file ${wav_filename}' => ${rc}"
        return 1
    fi
    local output_line=""
    local sample_info
    for sample_info in "${WAV_SAMPLES_LIST[@]}"; do
        local sample_line_list=( ${sample_info} )
        local sample_start_sec=${sample_line_list[0]}
        local sample_length_secs=${sample_line_list[1]}
        local sample_vals
        get_wav_levels  sample_vals ${wav_filename} ${sample_start_sec} ${sample_length_secs} ${rms_adjust}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: 'get_wav_levels  sample_vals ${wav_filename} ${sample_start_sec} ${sample_length_secs}' => ${rc}"
            return 1
        fi
        output_line="${output_line} ${sample_vals}"
    done
    local output_line_list=( ${output_line} )
    if [[ ${#output_line_list[@]} -ne 12 ]]; then
        wd_logger 1 "ERROR: expected 12 fields of dB info, but got only ${#output_line_list[@]} fields from calls to get_wav_levels()"
        return 1
    fi
    local return_rms_value
    local pre_rms_value=${output_line_list[3]}                                           # RMS level is the minimum of the Pre and Post 'RMS Tr dB'
    local post_rms_value=${output_line_list[11]}                                         # RMS level is the minimum of the Pre and Post 'RMS Tr dB'
    if [[  $(bc --mathlib <<< "${pre_rms_value} <  ${post_rms_value}") -eq "1" ]]; then
        return_rms_value=${pre_rms_value}
        wd_logger 2 "So returning rms_level ${return_rms_value} which is from pre_tx"
    else
        return_rms_value=${post_rms_value}
        wd_logger 2 "So returning rms_level ${return_rms_value} which is from post_tx"
    fi

    local signal_level_line="              ${output_line}   ${return_rms_value}"
    eval ${__return_var_name}=${return_rms_value}
    eval ${__return_string_name}=\"${signal_level_line}\"
    wd_logger 2 "Returning rms_value=${return_rms_value} and signal_level_line='${signal_level_line}'"
    return 0
}

### Runs wsprd and outputs new spots to ALL_WSPR.TXT.new
function decode_wspr_wav_file() {
    local wav_file_name=$1
    local wspr_decode_capture_freq_hz=$2
    local rx_khz_offset=$3
    local stdout_file=$4
    local wsprd_cmd_flags="$5"                  ### ${WSPRD_CMD_FLAGS}
    local wsprd_spreading_cmd_flags="$6"        ### ${WSPRD_CMD_FLAGS}
    local rc

    wd_logger 2 "Decode file ${wav_file_name} for frequency ${wspr_decode_capture_freq_hz} and send stdout to ${stdout_file}.  rx_khz_offset=${rx_khz_offset}, wsprd_cmd_flags='${wsprd_cmd_flags}'"
    local wspr_decode_capture_freq_hzx=${wav_file_name#*_}                                                 ### Remove the year/date/time
    wspr_decode_capture_freq_hzx=${wspr_decode_capture_freq_hz%_*}    ### Remove the _usb.wav
    local wspr_decode_capture_freq_hzx=$( bc <<< "${wspr_decode_capture_freq_hz} + (${rx_khz_offset} * 1000)" )
    local wspr_decode_capture_freq_mhz=$( printf "%2.4f\n" $(bc <<< "scale = 5; ${wspr_decode_capture_freq_hz}/1000000.0" ) )

    if ! [[  -f ALL_WSPR.TXT ]]; then
        touch  ALL_WSPR.TXT
    fi
    sort -k 1,2 -k 5,5 ALL_WSPR.TXT > ALL_WSPR.TXT.save
    cp -p ALL_WSPR.TXT.save ALL_WSPR.TXT

    decoder_fine_freq_flag "${WSPRD_CMD}" "" "^ *-F fine" "-F"
    local wsprd_fine_freq="${DECODER_FINE_FREQ_FLAG}"
    timeout ${WSPRD_TIMEOUT_SECS-110} nice -n ${WSPR_CMD_NICE_LEVEL} ${WSPRD_CMD} -c ${wsprd_cmd_flags} ${wsprd_fine_freq} -f ${wspr_decode_capture_freq_mhz} ${wav_file_name} > ${stdout_file}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: Command 'timeout ${WSPRD_TIMEOUT_SECS-110} nice -n ${WSPR_CMD_NICE_LEVEL} ${WSPRD_CMD} -c ${wsprd_cmd_flags} ${wsprd_fine_freq} -f ${wspr_decode_capture_freq_mhz} ${wav_file_name} > ${stdout_file}' returned error ${rc}"
        return ${rc}
    fi  
    sort -k 1,2 -k 5,5 ALL_WSPR.TXT > sort.tmp
    mv sort.tmp ALL_WSPR.TXT
    comm --nocheck-order -13 ALL_WSPR.TXT.save ALL_WSPR.TXT | sort -k 1,2 -k 5,5 > ALL_WSPR.TXT.new.tmp
    wd_logger 1 "wsprd added $(wc -l < ALL_WSPR.TXT.new.tmp) spots to ALL_WSPR.txt and we saved those new spots in ALL_WSPR.TXT.new.tmp:\n$(<  ALL_WSPR.TXT.new.tmp)"

    ### Start with the original ALL_WSPR.TXT and see what spots are reported by  wsprd.spreading 
    wd_logger 2 "Decoding WSPR a second time to obtain spreading information"
    cp -p ALL_WSPR.TXT.save ALL_WSPR.TXT
    local n_arg="-n"

    if [[ ${VERSION_ID} =~ 20.04 ]]; then
        n_arg=""    ## until we get a wsprd.spreading for U 20.04
    fi
    if [[ ${WSPRD_TWO_PASS-no} == "no" ]]; then
        wd_logger 2 "Skipping wsprd second pass because WSPRD_TWO_PASS == 'no'"
        >  ${stdout_file}.spreading
    else
        decoder_fine_freq_flag "${WSPRD_SPREADING_CMD}" "" "^ *-F fine" "-F"
        local wsprd_spreading_fine_freq="${DECODER_FINE_FREQ_FLAG}"
        timeout ${WSPRD_TIMEOUT_SECS-110} nice -n ${WSPR_CMD_NICE_LEVEL} ${WSPRD_SPREADING_CMD} ${n_arg} -c ${wsprd_spreading_cmd_flags} ${wsprd_spreading_fine_freq} -f ${wspr_decode_capture_freq_mhz} ${wav_file_name} > ${stdout_file}.spreading
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Command 'timeout ${WSPRD_TIMEOUT_SECS-110} nice -n ${WSPR_CMD_NICE_LEVEL} ${WSPRD_SPREADING_CMD} -n -c ${wsprd_spreading_cmd_flags} -f ${wspr_decode_capture_freq_mhz} ${wav_file_name} > ${stdout_file}.spreading' returned error ${rc}"
            # return ${rc}
        fi
    fi
    sort -k 1,2 -k 5,5 ALL_WSPR.TXT > sort.tmp
    mv sort.tmp ALL_WSPR.TXT
    comm --nocheck-order -13 ALL_WSPR.TXT.save ALL_WSPR.TXT | sort -k 1,2 -k 5,5 > ALL_WSPR.TXT.new.tmp.spreading
    wd_logger 1 "wsprd.spreading added $(wc -l < ALL_WSPR.TXT.new.tmp.spreading) spots to ALL_WSPR.txt and added those new spots in ALL_WSPR.TXT.nspreading_ew.tmp:\n$(<  ALL_WSPR.TXT.new.tmp.spreading)"
    cat  ALL_WSPR.TXT.new.tmp.spreading  >> ALL_WSPR.TXT.new.tmp
    ### Restore ALL_WSPR.TXT to its state before either of the decodes added spots
    mv   ALL_WSPR.TXT.save  ALL_WSPR.TXT

    ### Find the best set of spots from the two passes, giving preference to spots with WSPR-2 spreading information, and append them to ALL_WSPR.TXT so it can use them in the next decoding 
    awk -f ${AWK_FIND_BEST_SPOT_LINES} ALL_WSPR.TXT.new.tmp | sort -k 1,2 -k 5,5  >  ALL_WSPR.TXT.new
    cat  ALL_WSPR.TXT.new  >> ALL_WSPR.TXT
    wd_logger 1 "Added the $(wc -l < ALL_WSPR.TXT.new) spots which are the union of the standard and spreading decodes:\n$(< ALL_WSPR.TXT.new)" 

    truncate_file  ALL_WSPR.TXT  ${MAX_ALL_WSPR_SIZE}
    return ${rc}
}

declare WSPRD_BIN_DIR=${WSPRDAEMON_ROOT_DIR}/bin
declare WSPRD_X86_SPREADING_CMD=${WSPRD_BIN_DIR}/wsprd.spread_nodrift.x86
declare WSPRD_ARM_SPREADING_CMD=${WSPRD_BIN_DIR}/wsprd.spread_nodrift.arm
declare AWK_FIND_BEST_SPOT_LINES=${WSPRDAEMON_ROOT_DIR}/best_spots.awk
declare WSPR_CMD_NICE_LEVEL="${WSPR_CMD_NICE_LEVEL-19}"
declare JT9_CMD_NICE_LEVEL="${JT9_CMD_NICE_LEVEL-19}"

### Fine frequency (2026-11): ubersdr's jt9 --fine-freq (FST4W) and wsprd -F (WSPR) report each decode's frequency
### to 0.001 Hz: the decoder's own estimate plus the measured half-power point of the decoded signal.  On synthetic
### signals at known frequencies both are within about 0.3-0.5 mHz RMS of the truth, where the 0.1 Hz values they
### print without it are about 30 mHz RMS.  Only ubersdr builds that have the option accept it, so ask each decoder
### binary once (per path and mtime) and pass the option only when its help text lists it.
### WD_FINE_FREQ="no" turns it off for both.
declare WD_FINE_FREQ=${WD_FINE_FREQ-yes}
declare -A DECODER_FINE_FREQ_FLAGS=()
declare DECODER_FINE_FREQ_FLAG=""
### decoder_fine_freq_flag CMD HELP_ARGS GREP_PATTERN FLAG: sets DECODER_FINE_FREQ_FLAG to FLAG when 'CMD HELP_ARGS'
### prints a line matching GREP_PATTERN, else to "".  Call it in the decoding shell itself, not in $( ), so the
### answer is cached.
function decoder_fine_freq_flag() {
    local cmd=$1 help_args=$2 pattern=$3 flag=$4
    DECODER_FINE_FREQ_FLAG=""
    [[ "${WD_FINE_FREQ}" != "yes" ]] && return 0
    local key="${cmd}:$(stat -c %Y "${cmd}" 2>/dev/null)"
    if [[ -z "${DECODER_FINE_FREQ_FLAGS[${key}]+set}" ]]; then
        if timeout 10 ${cmd} ${help_args} < /dev/null 2>&1 | grep -q -- "${pattern}" ; then
            DECODER_FINE_FREQ_FLAGS[${key}]="${flag}"
        else
            DECODER_FINE_FREQ_FLAGS[${key}]=""
        fi
        wd_logger 1 "Decoder ${cmd} fine frequency flag: '${DECODER_FINE_FREQ_FLAGS[${key}]}'"
    fi
    DECODER_FINE_FREQ_FLAG="${DECODER_FINE_FREQ_FLAGS[${key}]}"
}
### WSPRD_TIMEOUT_SECS (110) is the right wall-clock kill for a 2 minute packet.  It is the WRONG one for
### an F5/F15/F30 packet: those have their own 5, 15 and 30 minute cycles, they all come due together at
### :00 and :30, and killing a jt9 at 110 seconds throws away a decode that had minutes of headroom --
### silently, since a killed decoder reports no spots.  So scale the kill with the packet length instead,
### still bounded, so a wedged jt9 can never hold a band until its wav files age out and are purged.  The
### 2 minute work which piles up behind a long decode is not lost: get_wav_file_list() hands it back as
### soon as the daemon asks again, so the band catches up by itself.
declare WD_LONG_DECODE_TIMEOUT_SECS="${WD_LONG_DECODE_TIMEOUT_SECS-300}"

declare WSPRD_STDOUT_FILE=wsprd_stdout.txt               ### wsprd stdout goes into this file, but we use wspr_spots.txt
declare MAX_ALL_WSPR_SIZE=200000                         ### Truncate the ALL_WSPR.TXT file once it reaches this size..  Stops wsprdaemon from filling ${WSPRDAEMON_TMP_DIR}/..
declare RAW_FILE_FULL_SIZE=1440000                       ### Approximate number of bytes in a full size one minute long raw or wav file

### We use 'soxi' to check the length of the 1 minute long wav files created by kiwirecorder.py in a field with the form HOURS:MINUTES:SECONDS.MILLISECONDS
### Because bash can only do integer comparisons, we strip the ':'s and '.' from that field
### As a result, valid wav files will bein the ranges from  6000 - (${MIN_VALID_RAW_WAV_SECONDS} * 100) to 5999
### or in the range from 10000 to (10000 + ${MIN_VALID_RAW_WAV_SECONDS})
### So this code gets the time duration of the wave file into an integer which has the form HHMMSSUU and thus can be compared by a bash expression
### Because the field rolls over from second 59 to minute 1, There can be no fields which have the values 6000 through 9999
declare WAV_FILE_MIN_HHMMSSUU=$(( ${MIN_VALID_RAW_WAV_SECONDS}  * 100  ))       ### by default this = 55 seconds ==  5500
declare WAV_FILE_MAX_HHMMSSUU=$(( 10000 + ( ${WAV_SECOND_RANGE} * 100) ))       ### by default this = 65 seconds == 10500

### If the wav recording daemon is running, we can calculate how many seconds until it starts to fill the raw file (if 0 length first file) or fills the 2nd raw file.  Sleep until then
function flush_wav_files_older_than()
{
    local reference_file=$1
    local rc

    if [[ ! -f ${reference_file} ]]; then
        wd_logger 1 "ERROR: can't find expected reference file '${reference_file}"
        return 1
    fi
    wd_logger 1 "Delete any files older than ${reference_file}"

    find -name '*wav' >& find.log
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'find -name '*wav' > find.log'=> ${rc}:\n$(< find.log)"
        return ${rc}
    fi
    local olders=0
    local newers=0
    local wav_file
    for wav_file in $(<find.log); do
        if [[ ${wav_file} -ot ${reference_file} ]]; then
            (( ++olders ))
            wd_logger 1 "Deleting older wav file '${wav_file}'"
            wd_rm ${wav_file}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: Deleting older wav file '${wav_file}', 'wd_rm ${wav_file}' => ${rc}"
            fi
        elif [[ ${wav_file} -nt ${reference_file} ]]; then
            (( ++newers ))
            wd_logger 2 "Found wav file '${wav_file}' is newer than ${reference_file}"
        else
            ### 'find' prepends './' to the filenames it returns, so we can't compare flenames.  But if two wav file timestamps in the same directory match each other, then they must be the same wav file
            wd_logger 1 "Found expected reference file ${reference_file}"
        fi
    done
    if [[ ${olders} -gt 0 || ${newers} -gt 0 ]]; then
        wd_logger 1 "Deleted ${olders} older wav files and/or found ${newers} new wav files"
    fi
    return 0
}

declare WD_RECORD_HDR_SIZE_BYTES=44                                ## wd-record writes a wav file header and then waits until the first sample of the next minute before starting to write samples to the file
declare WAV_FILE_SIZE_POLL_SECS=${WAV_FILE_SIZE_POLL_SECS-2}       ## Check that the wav file is growing every NN seconds, 2 seconds by default
function sleep_until_raw_file_is_full() {
    local filename=$1
    if [[ ! -f ${filename} ]]; then
        wd_logger 1 "ERROR: ${filename} doesn't exist"
        return 1
    fi
    local old_file_size=$( ${GET_FILE_SIZE_CMD} ${filename} )
    local new_file_size
    local start_seconds=${SECONDS}
    local rc

    sleep ${WAV_FILE_SIZE_POLL_SECS}
    while [[ -f ${filename} ]] && new_file_size=$( ${GET_FILE_SIZE_CMD} ${filename}) && [[ ${new_file_size} -eq ${WD_RECORD_HDR_SIZE_BYTES} || ${new_file_size} -gt ${old_file_size} ]]; do
        wd_logger 3 "Waiting for file ${filename} to stop growing in size. old_file_size=${old_file_size}, new_file_size=${new_file_size}"
        old_file_size=${new_file_size}
        sleep ${WAV_FILE_SIZE_POLL_SECS}
    done
    local loop_seconds=$(( SECONDS - start_seconds ))
    if [[ ! -f ${filename} ]]; then
        wd_logger 1 "ERROR: file ${filename} disappeared after ${loop_seconds} seconds"
        return 1
    fi
    wd_logger 2 "'${filename}' stopped growing after ${loop_seconds} seconds"

    local file_start_minute=${filename:11:2}
    local file_start_second=${filename:13:2}
    if [[ ${file_start_second} != "00" ]]; then
        wd_logger 2 "'${filename} starts at second ${file_start_second}, not at the required second '00', so delete this file which should be the first file created after startup AND any older wav files"

        flush_wav_files_older_than ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Deleting non 00 second wav file'${filename}', 'flush_wav_files_older_than ${filename}' => ${rc}"
        fi

        wd_rm ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Deleting non 00 second wav file'${filename}', 'wd_rm ${filename}' => ${rc}"
        fi
        return 2
    fi

    ### Previously, I had just checked the size of the wav file to validate the duration of the recording
    ### My guesess of the min and max valid wav file size in bytes were too narrow and useful wav files were being thrown away
    local wav_file_duration_hh_mm_sec_msec=$(soxi ${filename} | awk '/Duration/{print $3}')
    local wav_file_duration_integer=$(sed 's/[\.:]//g' <<< "${wav_file_duration_hh_mm_sec_msec}")

    wd_logger 1 "Got wav file ${filename} header which reports duration = ${wav_file_duration_hh_mm_sec_msec} => wav_file_duration_integer = ${wav_file_duration_integer}. WAV_FILE_MIN_HHMMSSUU=${WAV_FILE_MIN_HHMMSSUU}, WAV_FILE_MAX_HHMMSSUU=${WAV_FILE_MAX_HHMMSSUU}"

    if [[ 10#${wav_file_duration_integer} -lt ${WAV_FILE_MIN_HHMMSSUU} ]]; then          ### The 10#... forces bash to treat wav_file_duration_integer as a decimal, since its leading zeros would otherwise identify it at an octal number
        wd_logger 2 "The wav file stabilized at invalid too short duration ${wav_file_duration_hh_mm_sec_msec} which almost always occurs at startup. Flush this file since it can't be used as part of a WSPR wav file"

        flush_wav_files_older_than ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: While flushing too short wav file'${filename}', 'flush_wav_files_older_than ${filename}' => ${rc}"
        fi

        wd_rm ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: While flushing too shortwav file'${filename}', 'wd_rm ${filename}' => ${rc}"
        fi
        return 2
    fi
    if [[ 10#${wav_file_duration_integer} -gt ${WAV_FILE_MAX_HHMMSSUU} ]]; then
        ### If the wav file has grown to longer than one minute, then it is likely there are two kiwirecorder jobs running 
        ### We really need to know the IP address of the Kiwi recording this band, since this freq may be recorded by other other Kiwis in a Merged group
        local this_dir_path_list=( ${PWD//\// } )
        local kiwi_name=${this_dir_path_list[-2]}
        local kiwi_freq=${filename#*_}
              kiwi_freq=${kiwi_freq::3}
        local ps_output=$(ps aux | grep "${KIWI_RECORD_COMMAND}.*${kiwi_freq}.*${receiver_ip_address/:*}" | grep -v grep)
        local kiwirecorder_pids=( $(awk '{print $2}' <<< "${ps_output}" ) )
        if [[ ${#kiwirecorder_pids[@]} -eq 0 ]]; then
            wd_logger 1 "ERROR: wav file stabilized at invalid too long duration ${wav_file_duration_hh_mm_sec_msec}, but can't find any kiwirecorder processes which would be creating it;\n$(soxi ${filename})"
        else
            wd_kill ${kiwirecorder_pids[@]}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'wd_kill ${kiwirecorder_pids[*]}' => ${rc}"
            fi
            wd_logger 1 "ERROR: wav file stabilized at invalid too long duration ${wav_file_duration_hh_mm_sec_msec}, so there appear to be more than one instance of the KWR running. 'ps' output was:\n${ps_output}\nSo executed 'wd_kill ${kiwirecorder_pids[*]}'"
            echo ${force_abort}
        fi

        flush_wav_files_older_than ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Deleting non 00 second wav file'${filename}', 'flush_wav_files_older_than ${filename}' => ${rc}"
        fi

        wd_rm ${filename}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Deleting non 00 second wav file'${filename}', 'wd_rm ${filename}' => ${rc}"
        fi
        return 3
    fi
    wd_logger 2 "File ${filename} for minute ${filename:11:2} stabilized at size ${new_file_size} after ${loop_seconds} seconds"
    return 0
}

### Returns the minute and epoch of the first sample in 'filename'.  Variations in CPU and OS make using the file's timestamp a poor choice for the time source.
### So use the time in the file's name
function get_file_start_time_info() 
{
    local __epoch_return_variable_name=$1
    local __minute_return_variable_name=$2
    local file_name=$3
    local rc

    local epoch_from_file_stat=$( ${GET_FILE_MOD_TIME_CMD} ${file_name})
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: '${GET_FILE_MOD_TIME_CMD} ${file_name}' => ${rc}"
        return 1
    fi
    local minute_from_file_epoch=$( printf "%(%M)T" ${epoch_from_file_stat}  )

    local year_from_file_name="${file_name:0:4}"
    local month_from_file_name=${file_name:4:2}
    local day_from_file_name=${file_name:6:2}
    local hour_from_file_name=${file_name:9:2}
    local minute_from_file_name=${file_name:11:2}
    local file_spec_for_date_cmd="${month_from_file_name}/${day_from_file_name}/${year_from_file_name} ${hour_from_file_name}:${minute_from_file_name}:00"
    local epoch_from_file_name=$( date --date="${file_spec_for_date_cmd}" +%s )

    if [[ ${minute_from_file_epoch} != ${minute_from_file_name} ]]; then
        wd_logger 1 "INFO: minute_from_file_epoch=${minute_from_file_epoch} != minute_from_file_name=${minute_from_file_name}, but always use file_name times"
    fi
    
    wd_logger 1 "File '${file_name}' => epoch_from_file_stat=${epoch_from_file_stat}, epoch_from_file_name=${epoch_from_file_name}, minute_from_file_epoch=${minute_from_file_epoch}, minute_from_file_name=${minute_from_file_name}"

    eval ${__epoch_return_variable_name}=${epoch_from_file_name}
    eval ${__minute_return_variable_name}=${minute_from_file_name}
    return 0
}

###
### Get the epoch from the wav filename

function epoch_from_filename() 
{
    local file_name=${1##*/}  ## strip off the path leaving only the filename 
    local rc

    local file_date_format="${file_name:0:8} ${file_name:9:2}:${file_name:11:2}:${file_name:13:2}"
    local file_epoch=$(date -d "${file_date_format}" +%s)
    rc=$? ; if (( rc )); then
        wd_1ogger 1 "ERROR: 'date -d "${file_date_format}" +%s' => ${rc}"
        return ${rc}
    fi

    echo "${file_epoch}"
    return 0
}

### Get the minute from the wav filename
function minute_from_filename() 
{
    local file_name=${1##*/}  ## strip off the path leaving only the filename 

    echo "${file_name:11:2}"
    return 0
}

### If filename includes second 59, then rename it to next minute second 00
declare MIN_ACCEPTED_GAP=${MIN_ACCEPTED_GAP-50}       ## pcmrecord uses wall clock times, so fkilenames can have '59' seconds as start time
declare MAX_ACCEPTED_GAP=${MAX_ACCEPTED_GAP-70}
declare FILE_NAME_REJECT_SECONDS_MIN=$(( 60 - MIN_ACCEPTED_GAP ))                 ### Filenames outside the range of 50-59 an 0-10 will be rejected
declare FILE_NAME_REJECT_SECONDS_MAX=$(( 60 - FILE_NAME_REJECT_SECONDS_MIN ))
declare WAV_FILE_NAME_MAX_SECONDS_OFFSET=${WAV_FILE_NAME_MAX_SECONDS_OFFSET-3}    ### get_wav_file_list() flushes a wav file named more than this many seconds from a minute boundary, i.e. the partial first file written by a recorder started mid-minute

function adjust_file_named_59_seconds_to_nearest_minute() {
    local __return_new_file_path=$1
    local adjust_current_file_path=$2

    local adjust_current_file_dir=${adjust_current_file_path%/*}
    local adjust_current_file_name=${adjust_current_file_path##*/}
    local adjust_current_file_minutes=${adjust_current_file_name:11:2}
    local adjust_current_file_seconds=${adjust_current_file_name:13:2}
    local adjust_current_file_Z_to_end="Z_${adjust_current_file_name##*Z_}"

    if [[ "${adjust_current_file_seconds}" == "00" ]]; then
        wd_logger 2 "File ${adjust_current_file_path##*/} is named for second 0, so nothing to do"
        eval ${__return_new_file_path}=${adjust_current_file_path}      ## By default don't rename the file
        return 0
    fi

    if [[ "${ADJUST_FILENAME_TO_NEAREST_SECOND_ZERO-no}" == "no" ]]; then
        wd_logger 1 "ERROR: ADJUST_FILENAME_TO_NEAREST_SECOND_ZERO is 'no' but '${adjust_current_file_path##*/}' is named for second '${adjust_current_file_seconds}' not the expected '00'"
        eval ${__return_new_file_path}=${adjust_current_file_path}      ## By default don't rename the file
        return 0
    fi

    local current_file_seconds_int=$(( 10#${adjust_current_file_seconds} ))
    if (( current_file_seconds_int > FILE_NAME_REJECT_SECONDS_MIN && current_file_seconds_int < FILE_NAME_REJECT_SECONDS_MAX )); then
        wd_logger 1 "ERROR: File ${adjust_current_file_path##*/} is named for second ${adjust_current_file_seconds}, which is not in the acceptable range of ${FILE_NAME_REJECT_SECONDS_MAX} to ${FILE_NAME_REJECT_SECONDS_MIN} seconds, so dump the file"
        wd_rm ${adjust_current_file_path}
        return 1
    fi
    ### This file is named for second 50-70, so rename it to second 00 of the nearest minute
    local adjust_current_file_epoch=$(epoch_from_filename ${adjust_current_file_path} )
    local nearest_minute_epoch=$(( (adjust_current_file_epoch + 30) /60 * 60 ))

    local nearest_minute_file_path=$(printf "%s/%(%Y%m%dT%H%M%S)T%s" "${adjust_current_file_dir}" "${nearest_minute_epoch}" "${adjust_current_file_Z_to_end}")
    wd_logger 1 "Renaming the second ${adjust_current_file_seconds} file ${adjust_current_file_path##*/} to the nearest minute ${nearest_minute_file_path##*/}"

    local rc
    mv ${adjust_current_file_path} ${nearest_minute_file_path}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: failed ' mv ${adjust_current_file_path##*/} ${nearest_minute_file_path}' => ${rc}"
        return 3
    fi
    wd_logger 1 "File ${adjust_current_file_path##*/} is named for second ${adjust_current_file_seconds}, so rename it to second 00 of the nearest minute ${nearest_minute_file_path##*/}"
    eval ${__return_new_file_path}=${nearest_minute_file_path}      ## By default don't rename the file
}

### Given a list of filenames, start from the newest file, the one at the end of the list (i.e. [-1]), and work towards the front of the list
### Make sure that each earlier filename is 1 minute earlier.  If not, then flush all the older files from the list
function cleanup_wav_file_list()
{
    local __return_clean_files_string_name=$1
    local check_file_list=( $2 )
    local rc

    wd_logger 2 "Testing list of ${#check_file_list[@]} raw files: '${check_file_list[*]}'"

    if (( ! ${#check_file_list[@]} )); then
        wd_logger 1 "ERROR: check_file_list[] is empty"
        return 1
    fi
    local epoch_of_newest_file=$( epoch_from_filename "${check_file_list[-1]}" )
    wd_logger 2 "Checking for valid list of wav_raw files which end with file ${check_file_list[-1]} = epoch ${epoch_of_newest_file} = minute $(( ( ${epoch_of_newest_file} % 3600 ) / 60 ))"

    local flush_files="no"

    ### Walk back from the end of the file list verifying that each preceeding file starts one minute earlier and is full sized.
    ### If a invalid file is found, flush it and all earlier files
    local raw_file_index=$(( ${#check_file_list[@]} - 2 ))  ### Start testing the second to last file in the list
    local epoch_of_last_file=${epoch_of_newest_file}        ### So the epoch of the last file is the last
    local return_clean_files_string="${check_file_list[-1]}" ### The last file is clean

    ### Now walk backwards through the check_file_list[] verifying that each file is full length and 60 seconds earlier than than its successor file
    while (( raw_file_index )); do
        local test_file_name
        test_file_name=${check_file_list[${raw_file_index}]}
        wd_logger 2 "Testing file ${test_file_name}"
        if [[ ${flush_files} == "yes" ]]; then
            wd_logger 1 "flush_files == 'yes', so flushing file ${test_file_name}"
            wd_rm ${test_file_name}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: for flush_files == 'yes' ${test_file_name}',  'wd_rm ${test_file_name}' => ${rc}"
            fi
            (( --raw_file_index ))
            continue
        fi
        is_valid_wav_file ${test_file_name} ${MIN_VALID_RAW_WAV_SECONDS} ${MAX_VALID_RAW_WAV_SECONDS}
        rc=$? ; if (( rc )); then
            ### Found a wav file with invalid size
            wd_logger 1 "ERROR: found wav file '${test_file_name}' has invalid size.  Flush it and all earlier wav files"
            wd_rm ${test_file_name}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: Failed to flush the first invalid file we found, ${test_file_name}',  'wd_rm ${test_file_name}' => ${rc}"
            fi
            flush_files="yes"
            (( --raw_file_index ))
            continue
        fi
        ### wav file size is valid
    
        local epoch_of_test_file=$( epoch_from_filename ${test_file_name} )
        wd_logger 2 "test_file_name=${test_file_name} = ${epoch_of_test_file} = minute $(( ( ${epoch_of_test_file} % 3600 ) / 60 ))"
: <<'COMMENTED_OUT_LINES'
       ### see if it is one minute (60 second) earlier than the previous file
        local file_epoch_gap=$(( ${epoch_of_last_file} - ${epoch_of_test_file} ))
        if [[ ${file_epoch_gap} -ne 60 ]]; then
            wd_logger 1 "ERROR: test_file_name=${test_file_name} is file_epoch_gap=${file_epoch_gap} seocnds, not 1 minute (60 seconds), earlier than the next file in the list.  So delete it and all earlier files in the list"
            local rc
            wd_rm ${test_file_name}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: Failed to flush ${test_file_name}' which is not one minute earlier than the next wav file in the list: 'wd_rm ${test_file_name}' => ${rc}"
            fi
            flush_files="yes"
            wd_logger 1 "test_file_name=${test_file_name} is 1 minute (60 seconds) earlier than the next file in the list"
            epoch_of_last_file=${epoch_of_test_file}
            (( --raw_file_index ))
            continue
        fi
COMMENTED_OUT_LINES
        wd_logger 2 "test_file_name='${test_file_name}' from index ${raw_file_index} is clean and 60 seconds earlier the the next file in the list.  Proceed to check previous file on the list"
        epoch_of_last_file=${epoch_of_test_file}
        return_clean_files_string="${return_clean_files_string} ${test_file_name}"
        (( --raw_file_index ))
    done
 
    local clean_files_list=( ${return_clean_files_string} )

    wd_logger 2 "Given check_file_list[${#check_file_list[@]}]     ='${check_file_list[*]}'"
    wd_logger 2 "Returning clean_file_list[${#clean_files_list[*]}] ='${clean_files_list[*]}'"
    if [[ ${#check_file_list[@]} -ne ${#clean_files_list[*]} ]]; then
        wd_logger 1 "ERROR: Found errors in wav file list, so cleaned list check_file_list[${#check_file_list[@]}]='${check_file_list[*]}' => clean_file_list[${#clean_files_list[*]}]='${clean_files_list[*]}'"
    fi
    eval ${__return_clean_files_string_name}=\"${return_clean_files_string}\"
    return 0
} 

### Is the KA9Q recorder (wd-record or pcmrecord) still writing FILE_PATH?  This replaces 'lsof FILE_PATH', which walks the open
### files of every process on the host to answer a question about one: 0.155 s a call at ON5KQ-BL, 300 calls and ~21 CPU-s a
### two minute cycle.  The recorder writes its files into its own working directory, so find it there once, remember its pid
### per directory, and look only through its /proc/PID/fd: '-ef' compares the device and inode each fd link points at, and
### neither forks.  A recorder restarted since is found again; with no recorder found this falls back to lsof.
declare -A WD_RECORDER_PID_OF_DIR=()
declare WD_RECORDER_PID=""

### Sets WD_RECORDER_PID to the wd-record or pcmrecord whose working directory is DIR and returns 0, else returns 1
function find_recorder_working_in_dir() {
    local dir=$1
    WD_RECORDER_PID="${WD_RECORDER_PID_OF_DIR[${dir}]-}"
    if pid_is_running "${WD_RECORDER_PID}" && [[ /proc/${WD_RECORDER_PID}/cwd -ef ${dir} ]]; then
        return 0
    fi
    WD_RECORDER_PID=""
    local proc_dir comm
    for proc_dir in /proc/[0-9]*; do
        [[ ${proc_dir}/cwd -ef ${dir} ]] || continue
        read -r comm < ${proc_dir}/comm 2> /dev/null || continue
        if [[ ${comm} == "wd-record" || ${comm} == "pcmrecord" ]]; then
            WD_RECORDER_PID=${proc_dir#/proc/}
            WD_RECORDER_PID_OF_DIR[${dir}]=${WD_RECORDER_PID}
            wd_logger 2 "The recorder writing in ${dir} is pid ${WD_RECORDER_PID}"
            return 0
        fi
    done
    return 1
}

function wav_file_is_open_by_recorder() {
    local file_path=$1
    local file_directory="${file_path%/*}"
    if ! find_recorder_working_in_dir ${file_directory}; then
        wd_logger 2 "Found no wd-record or pcmrecord working in ${file_directory}, so asking lsof whether ${file_path} is open"
        lsof ${file_path} >& /dev/null
        return $?
    fi
    local recorder_pid=${WD_RECORDER_PID}
    local fd_link
    for fd_link in /proc/${recorder_pid}/fd/*; do
        if [[ ${fd_link} -ef ${file_path} ]]; then
            return 0
        fi
    done
    return 1
}

function file_is_open() {
    local file_path="${1}"
    local kiwirecorder_file_must_be_closed_seconds=${2}  ### If the file is being written by kiwirecorder, then typically wait for it to be 2+ seconds old before report back that the wav file is filled

    local file_directory="${file_path%/*}"
    if [[ "${file_directory}" != "${PWD}" ]]; then
        if wav_file_is_open_by_recorder ${file_path}; then
             wd_logger 1 "Running in ${PWD}, ${file_path} is open"
             return 0
         else
             wd_logger 1 "Running in ${PWD}, ${file_path} is closed"
             return 1
        fi
    else
        local  file_age_seconds=$(( $(date +%s) - $(stat --format=%Y ${file_path}) ))
         if (( file_age_seconds < kiwirecorder_file_must_be_closed_seconds )); then
             wd_logger 1 "'${file_path}' has been closed only for ${file_age_seconds}, so we can assume kiwirecorder is still writing to it"
             return 0
         else
             wd_logger 1 "'${file_path}' has been closed for  ${file_age_seconds} which is more than the ${kiwirecorder_file_must_be_closed_seconds} seconds we expect will signal that kiwirecorder is finished writing sampled to it. So consider it a closed file"
             return 1
         fi
    fi
}

declare last_wav_file_name=""
declare wav_file_create_time_log_file="./wav_file_create_time.log"  ### each RX888 band has its own create lime log file
declare WWV_START_CMD="${WSPRDAEMON_ROOT_DIR}/wwv_start.py"
if ! [[ -x $WWV_START_CMD ]]; then
    wd_logger 1 "ERROR: can't find expected program '$WWV_START_CMD'"
    return 1
fi

function log_wav_file_create_times() {
    local wav_file_name="$1"

    wd_logger 1 "Logging wav file '$wav_file_name' create time line to $wav_file_create_time_log_file"

    if [[ ! -f "$wav_file_name" ]]; then
        wd_logger 1 "ERROR: can't find '$wav_file_name'"
        return 1
    fi

    if [[ -z "$last_wav_file_name" ]]; then
        echo "$(date): ================ starting decoding ==============="  >> "$wav_file_create_time_log_file"
        last_wav_file_name="$wav_file_name"
    fi
    local file_stat_list=($( stat "$wav_file_name"  | awk '/File/{printf "%s:", $2} /Size/{printf " Size:%s", $2} /Birth/{printf " Birth:%s", $3} /Change/{printf " Change:%s", $3}  END {printf "\n"}' ))

    file_stat_list[4]="Tone_burst_offset:Not_measured"
    if [[ ${WWV_TONE_BURST_LOGGING-no} == "yes" && "$wav_file_name" =~ WWV ]]; then
        if ! [[ -x ${WSPRDAEMON_ROOT_DIR}/venv/bin/python3 ]]; then
            wd_logger 1 "ERROR: WWV_TONE_BURST_LOGGING='yes' in WD.conf, but the needed 250 MB python virtual environment '${WSPRDAEMON_ROOT_DIR}/venv/bin/python3' is not installed.  So skipping this feature"
            return 0
        fi
        local wwv_burst_offset_msecs=0
        wwv_burst_offset_msecs=$( $WWV_START_CMD "$wav_file_name" )
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: `$WWV_START_CMD $wav_file_name` => ${rc}"
        else
            file_stat_list[4]="Tone_burst_offset:${wwv_burst_offset_msecs// /_}"      ### For ease of parsing, replace' 's with '_'s
            wd_logger 1 "Found that the tone burst which starts each second is $wwv_burst_offset_msecs from the begining of '$wav_file_name'"
        fi
    fi
    echo "${file_stat_list[0]}  ${file_stat_list[1]}  ${file_stat_list[3]}  ${file_stat_list[2]}  ${file_stat_list[4]}"  >> "$wav_file_create_time_log_file"
    truncate_file "$wav_file_create_time_log_file" ${MAX_CREATE_TIME_LOG-2000000}     ### Default is to truncate this log file to 2 MB 
    return 0
}

function file_is_closed_or_last_write_was_seconds_ago() {
    local file_path="${1}"
    local wait_for_no_writes_seconds=${2}                ### Tyypicaly we wait for 60+ seconds for a one minute file to be filled
    local kiwirecorder_file_must_be_closed_seconds=${3}  ### If the file is being written by kiwirecorder, then typically wait for it to be 2+ seconds old before report back that the wav file is filled

    local file_directory="${file_path%/*}"
    if [[ "${file_directory}" != "${PWD}" ]]; then
        wd_logger 2 "Checking ${file_path} is not in ${PWD}, so assuming it is being written by pcmrecord and ths wait for it to be closed"
        local start_second=${SECONDS}
        if ! wav_file_is_open_by_recorder ${file_path}; then
             wd_logger 2 "The file ${file_path} is closed"
             return 0
         else
            wd_logger 2 "The file ${file_path} is open so run 'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${file_path}' so we wakeup when it is closed"
            inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${file_path} >& /dev/null
            rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: After $(( SECONDS - start_second )) seconds, 'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${file_path}' => ${rc}"
                return ${rc}
            else
                log_wav_file_create_times "${file_path}"

                local date_time_list=( $(stat ${file_path} | awk '/Modify/{printf "%s %s", $2, $3} ') )
                local date=${date_time_list[0]}
                local hhmmss=${date_time_list[1]%.*}
                local microseconds=${date_time_list[1]##*.}
                local seconds=$(( 10#${hhmmss##*:} ))                  ### converts second 00-59 to a decimal integer 
                local max_delay_secs=${RECORDING_MAX_DELAY_SECONDS-2}  ### If 'stat' reports last write is greater than 2 seconds 
                local min_early_secs=${RECORDING_MIN_EARLY_SECONDS-59} ### and it is earlier than second 59, then log error
                if (( (seconds > max_delay_secs) && (seconds < min_early_secs) )); then
                    wd_logger 1 "ERROR: File ${file_path##*/} last write time ${date_time_list[*]} is not in second 00"
                else
                    wd_logger 1 "File ${file_path##*/} last write time ${date_time_list[*]} shows it has been closed in second $seconds after a wait of $(( SECONDS - start_second )) seconds"
                fi
                return 0
            fi
        fi
    fi

    wd_logger 2 "Check that file in ${PWD} has not been written for ${wait_for_no_writes_seconds} seconds since it is probably being written by kiwirecorders which opens and closes the file every second to write new samples"
    local file_age_seconds=0
    local stat_output
    local timeout=${wait_for_no_writes_seconds}

    while (( --timeout >= 0 )); do
        if ! stat_output=$(stat --format=%Y "${file_path}" 2>/dev/null); then
            wd_logger 1 "ERROR: stat failed on '${file_path}' - file may have disappeared"
            sleep 2
            return 2
        fi
        file_age_seconds=$(( $(date +%s) - stat_output ))
        if (( file_age_seconds >= kiwirecorder_file_must_be_closed_seconds )); then
            wd_logger 2 "File ${file_path} has been closed for ${file_age_seconds} seconds, so we can assume kiwirecorder is really done with it"
            return 0
        fi
        wd_logger 2 "File ${file_path} is only ${file_age_seconds} seconds old, so sleep 1 second and check again"
        sleep 1
    done

    wd_logger 1 "ERROR: timeout after ${wait_for_no_writes_seconds} seconds while waiting for ${file_path} to be at least ${kiwirecorder_file_must_be_closed_seconds} seconds old"
    return 1
}

### Scott's pcmrecord creates the first wav file only at the next second 59 to second 00 transition
### so when pcmrecord is running but there is no wav file being recorded, wist up to 60+ seconds for the wav file to appear
declare MAX_SECONDS_TO_WAIT_FOR_FIRST_WAV=${MAX_SECONDS_TO_WAIT_FOR_FIRST_WAV-62}
function wait_for_pid_to_run_seconds()
{
    local pid_to_wait_for=$1
    local rc

    wd_logger 1 "Wait for pid ${pid_to_wait_for} to be running for more than ${MAX_SECONDS_TO_WAIT_FOR_FIRST_WAV} seconds or until the next second 59->00 transition"

    local pid_start_date=$(ps -o lstart= -p ${pid_to_wait_for})
    rc=$? ; if (( ${rc} )); then
        wd_logger 1 "ERROR: pcmrecording 'ps -o lstart= -p ${pcmrecord_pid}'=> $rc}"
        return ${rc}
     fi
     local pid_start_epoch=$( date -d "${pid_start_date}" +%s )
     rc=$? ; if (( rc )); then
         wd_logger 1 "ERROR: 'date -d "${pid_start_date}" +%' => ${rc}"
         echo ${force_abort}
     fi
     if [[ -z "${pid_start_epoch}" ]]; then
         wd_logger 1 "ERROR: 'date -d "${pid_start_date}" +%' => ${rc}, but it returned an empty epoch"
         echo ${force_abort}
     fi
     local seconds_since_pid_start=$(( EPOCHSECONDS - pid_start_epoch ))
     local second_in_minute=$(( EPOCHSECONDS % 60 ))
     local seconds_to_sleep=$(( 60 - second_in_minute + 2))
     #wd_logger 1 "At current second ${second_in_minute} there are ${seconds_to_sleep} seconds before we look to see if the first wav file has appeared. So sleep for ${seconds_to_sleep} seconds"
     wd_sleep ${seconds_to_sleep}
     wd_logger 2 "Woke up after ${seconds_to_sleep} seconds"
     return 0
}

### Waits for wav files needed to decode one or more of the WSPR packet length wav file  have been fully recorded
### Then returns zero or more space-seperated strings each of which has the form 'WSPR_PKT_SECONDS:ONE_MINUTE_WAV_FILENAME_0,ONE_MINUTE_WAV_FILENAME_1[,ONE_MINUTE_WAV_FILENAME_2...]'
function wait_until_newest_tmp_file_is_closed() 
{
    local wav_file_dir_path=$1
    local wav_file_regex=$2
    local receiver_name=$3
    local receiver_band=$4

    wd_logger 2 "Starting with args: wav_file_dir_path=${wav_file_dir_path}, wav_file_regex=${wav_file_regex}, receiver_name=${receiver_name}, receiver_band=${receiver_band}"

    local newest_tmp_wav_file
    local rc

    while true; do
        wd_logger 1 "Looking for a '${wav_file_regex}' file in ${wav_file_dir_path}"
        ### WD's mutex library creates and almost immediately deletes transient ...mutex.lock directories.  If find finds a mutex.lock directory and then it disappaears 
        ### during the filtering stage of find, then find prints a 'No such file or directory' message to stderr
        ### Since I can't suppress those messages, direct stderr to /dev/null so those messages don't appear in the user's terminal window
        find  "${wav_file_dir_path}" -maxdepth 1 -type f \( -name "${wav_file_regex}" -o -name "${wav_file_regex}.tmp" \)  >find.log 2>/dev/null
        rc=$?; if (( rc )); then
            ### A failed 'find' here -- or a failed '>find.log' redirect, which reports the same rc without ever running find -- almost always means
            ### this daemon's own directory has been deleted out from under it.  systemd-logind's RemoveIPC does exactly that to /dev/shm/wsprdaemon
            ### when the last 'wsprdaemon' login session ends on a host where 'loginctl enable-linger wsprdaemon' has never been run: on n6gn5
            ### 2026-09-14 every decoding daemon died right here on 'force_abort: unbound variable' and each band lost its cycle.  Return to the
            ### caller, which recreates the tree and respawns the recorder, instead of killing this daemon.
            if ! [[ -d "." ]]; then
                wd_logger 1 "ERROR: this decoding daemon's working directory has been deleted, so return to the caller which will recreate it"
            elif ! [[ -d "${wav_file_dir_path}" ]]; then
                wd_logger 1 "ERROR: the wav file directory ${wav_file_dir_path} has been deleted, so return to the caller which will recreate it"
            else
                wd_logger 1 "ERROR: 'find  ${wav_file_dir_path} -maxdepth 1 -type f \( -name ${wav_file_regex} -o -name ${wav_file_regex}.tmp \)' => ${rc}"
            fi
            sleep 1
            return 1
        fi
        newest_tmp_wav_file=$(sort find.log | tail -1 )
        if [[ -n "${newest_tmp_wav_file}" ]]; then
            wd_logger 1 "Found the newest tmp file ${newest_tmp_wav_file}, so execute 'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${newest_tmp_wav_file} to wait for it to be closed"
            local timeout
            for (( timeout=0; timeout < 5; ++timeout )); do
                if [[ -f "${newest_tmp_wav_file}" ]]; then
                    wd_logger 1 "Found ${newest_tmp_wav_file} exists after ${timeout} seconds"
                    break
                fi
                wd_logger 1 "WARNING: can't find expected file ${newest_tmp_wav_file}, so sleeping 1"
                sleep 1
            done
            if ! [[ -f "${newest_tmp_wav_file}" ]]; then
                wd_logger 1 "Timeout waiting for the expected file ${newest_tmp_wav_file} exists after ${timeout} seconds"
                return 1
            fi

            ### Is anybody still writing it?  When the recorder died (killed by the mDNS repair, or crashed) the newest file
            ### is an orphan that never gets a close_write, this wait timed out, the caller retried, and the band sat idle
            ### for good while the stale files kept it out of the "no wav files, spawn a recorder" branch (N8GA-6M 2026-09-06).
            local _rec_ip; _rec_ip=$( get_receiver_ip_from_name ${receiver_name} )
            ### A recorder working in the file's own directory answers that without 'ps aux', which lists every process on the host
            ### and ran for every KA9Q band every minute; only when none is found there does the original search confirm it.
            if [[ ${receiver_name} =~ ^KA9Q ]] && ! find_recorder_working_in_dir "${newest_tmp_wav_file%/*}" \
                    && ! ps aux | grep -E "(wd-record|pcmrecord) .*${_rec_ip}" | grep -v grep > /dev/null; then
                wd_logger 1 "ERROR: no recorder for ${_rec_ip} is running, so ${newest_tmp_wav_file} is an orphan: deleting it and spawning a recorder"
                rm -f "${newest_tmp_wav_file}"
                spawn_wav_recording_daemon ${receiver_name} ${receiver_band}
                (( $? == WD_RECORDER_RADIOD_DOWN_RC )) && wd_sleep 60       ### its radiod is down; do not spin
                return 1
            fi
            inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${newest_tmp_wav_file} >& inotifywait.log # /dev/null
            rc=$? ; if (( rc == 0 )); then
                ### I expect this is the normal path through this function
                wd_logger 1 "'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${newest_tmp_wav_file}' => ${rc}, so that file is closed or deleted and we can return"
                return 0
            else
                wd_logger 1 "ERROR: unexpected that 'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${newest_tmp_wav_file}' => ${rc}':\n$(<inotifywait.log)"
                # printf "$(date): ERROR: unexpected that 'inotifywait --timeout ${INOTIFYWAIT_TIMEOUT_SECS-62} --event close_write,delete_self,move_self ${newest_tmp_wav_file}' => ${rc}':\n$(<inotifywait.log)\n " >&2
                return 1
                # echo ${force_abort}
            fi
        else
            ### We found no '*wav*' files, so make sure pcmrecord is running
            local receiver_ip=$(get_receiver_ip_from_name  ${receiver_name})
            local pcm_dns_regex
            if [[ "${receiver_name}" =~ ^KA9Q ]]; then
                pcm_dns_regex="\(pcmrecord\|wd-record\) .*${receiver_ip}"     ### the recorder has been wd-record since 1/2026; 'pcmrecord' alone never matched, so every band logged "couldn't extract a PID" once a second
            else
                pcm_dns_regex="kiwirecorder.py.*${receiver_ip}"
            fi
            wd_logger 1 "We found no '*wav*' files for ${receiver_name} ${receiver_band}, so make sure ps reports a '${pcm_dns_regex}' which would create it is running"

            local ps_output=$( ps aux | grep "${pcm_dns_regex}" | grep -v grep )
            if [[ -z "${ps_output}" ]]; then
                wd_logger 1 "Found no '${wav_file_regex}' file and there is no pcmrecord running, so spawn a new pcmrecord"
                spawn_wav_recording_daemon ${receiver_name} ${receiver_band}
                rc=$? ; if (( rc == WD_RECORDER_RADIOD_DOWN_RC )); then
                    wd_logger 2 "The radiod publishing ${receiver_ip} is not running (spawn_wav_recording_daemon already said so), so wait a minute before looking again"
                    wd_sleep 60
                    return 1
                elif (( rc )); then
                    wd_logger 1 "ERROR: 'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' => ${rc}"
                    sleep 2
                    return 1
                fi
                ps_output=$( ps aux | grep "${pcm_dns_regex}" | grep -v grep )
                wd_logger 2 "'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' has spawned the wav file recorder and 'ps aux  | grep '${pcm_dns_regex}'' now outputs:\n${ps_output}"
            fi
            local pcmrecord_pid=$(echo "${ps_output}" | awk '{print $2}')
            if [[ -z "${pcmrecord_pid}" ]]; then
                local ps_pcm_all="$(ps aux | grep record | grep -v grep)"
                wd_logger 1 "ERROR: 'ps aux | grep '${pcm_dns_regex}' | grep -v grep' returned no error, but we couldn't extract a PID from ps's :\n'${ps_pcm_all}'.  Perhaps MC stream is not present on LAN."
                sleep 1
                return 1
            fi
            wd_logger 1 "Found no '${wav_file_regex}.*' file(s) but wait for the kiwi.. or wd-record wav file recorder with PID ${pcmrecord_pid} to be running until the next second 59 to second 00 transition"
            wait_for_pid_to_run_seconds ${pcmrecord_pid}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: unexpected error 'wait_for_pid_to_run_seconds ${pcmrecord_pid}' => ${rc}"
                echo ${force_abort}
            fi
            wd_logger 1 "After that wait look for a '${wav_file_regex}' file in ${wav_file_dir_path}"
            local after_wait_file_list=( $(find  "${wav_file_dir_path}" -maxdepth 1 -type f \( -name "${wav_file_regex}" -o -name "${wav_file_regex}.tmp" \) 2>find.stderr ) )
            rc=$?; if (( rc )); then
                ### Same failure mode as the 'find' at the top of this loop: usually this daemon's directory or ${wav_file_dir_path} has been
                ### deleted.  Let the caller recreate it rather than aborting the daemon.  The bare 'echo -e' that used to be here wrote the
                ### error onto this function's stdout, which no caller reads.
                if ! [[ -d "." ]]; then
                    wd_logger 1 "ERROR: this decoding daemon's working directory has been deleted, so return to the caller which will recreate it"
                elif ! [[ -d "${wav_file_dir_path}" ]]; then
                    wd_logger 1 "ERROR: the wav file directory ${wav_file_dir_path} has been deleted, so return to the caller which will recreate it"
                else
                    wd_logger 1 "ERROR: 'find  ${wav_file_dir_path} -maxdepth 1 -type f \( -name ${wav_file_regex} -o -name ${wav_file_regex}.tmp \)' => ${rc}:\n$(cat find.stderr 2>/dev/null)"
                fi
                sleep 1
                return 1
            fi
            if (( ${#after_wait_file_list[@]} )); then
                wd_logger 1 "${#after_wait_file_list[@]} wav file(s) appeared after the wait.  So go back and wait for the newest wav file to be closed"
            elif [[ -n "$( find "${wav_file_dir_path}" -maxdepth 1 -name '*.wav*' -mmin -2 2>/dev/null | head -1 )" ]]; then
                ### The recorder IS writing files for OTHER channels of this stream, so it is not deaf: radiod is simply not
                ### producing this band's channel (ka9q-radio 2026.08 silently drops 40.68 MHz: 16 of 17 WSPR channels start).
                ### Killing the shared recorder here truncated every other band's file every few minutes and no 2-minute
                ### file ever completed (ZD8GB 2026-09-06, band 8).  Complain and wait instead.
                wd_logger 1 "ERROR: the recorder (pid ${pcmrecord_pid}) writes wav files for other channels but none for ${receiver_band} (${wav_file_regex}): radiod is not producing this channel.  Check the radiod conf and its journal ('N channels started') and remove the band from the WD schedule if radiod cannot make it.  Sleeping 120 seconds"
                wd_sleep 120
            else
                wd_logger 1 "ERROR: no wav file for ANY channel appeared after waiting for the next second 59->00 transition, so kill the deaf pcmrecord ${pcmrecord_pid} and let the recording daemon restart it"
                sudo kill ${pcmrecord_pid} >& /dev/null
            fi
        fi
    done
    wd_logger 1 "ERROR: that forver loop should never reach here"
    echo ${force_abort}
}

function get_wav_file_list() {
    local return_variable_name=$1  ### returns a string with a space-separated list each element of which is of the form MODE:first.wav[,second.wav,...]
    local receiver_name=$2         ### Used when we need to start or restart the wav recording daemon
    local receiver_band=$3           
    local receiver_modes=$4
    local rc

    local     target_modes_list=( ${receiver_modes//:/ } )     ### Argument has form MODE1[:MODE2...] put it in local array
    local -ia target_minutes_list=( $( IFS=$'\n' ; echo "${target_modes_list[*]/?/}" | sort -nu ) )        ### Chop the "W" or "F" from each mode element to get the minutes for each mode  NOTE THE "s which are requried if arithmatic is being done on each element!!!!
    if [[ " ${target_minutes_list[*]} " =~ " 0 " ]] ; then
        ### The configuration validtor verified that jobs which have mode 'W0' specified will have no other modes
        ### In mode W0 we are only going to run the wsprd decoder in order to get the RMS can C2 noise levels
        wd_logger 1 "Found that mode 'W0' has been specified"
        target_minutes_list=( 2 )
    fi
    local -ia target_seconds_list=( "${target_minutes_list[@]/%/*60}" ) ### Multiply the minutes of each mode by 60 to get the number of seconds of wav files needed to decode that mode  NOTE that both ' and " are needed for this to work
    local oldest_file_needed=${target_seconds_list[-1]}

    wd_logger 2 "Start with args '${return_variable_name} ${receiver_name} ${receiver_band} ${receiver_modes}', then receiver_modes => ${target_modes_list[*]} => target_minutes=( ${target_minutes_list[*]} ) => target_seconds=( ${target_seconds_list[*]} )"
    ### This code requires  that the list of wav files to be generated is in ascending seconds order, i.e "120 300 900 1800)

    if [[ "${TEST_RECORDING_DAEMON-yes}" != "yes" ]]; then
        wd_logger 2 "Configured not to spawn_wav_recording_daemon()"
    else
        wd_logger 2 "Execute 'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' to be sure the wav file recorder is running"
        spawn_wav_recording_daemon ${receiver_name} ${receiver_band}
        rc=$? ; if (( rc == WD_RECORDER_RADIOD_DOWN_RC )); then
            wd_logger 2 "The radiod for ${receiver_name} is not running, so there will be no wav files; wait a minute"
            wd_sleep 60
            return ${rc}
        elif (( rc )); then
            wd_logger 1 "ERROR: 'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' => ${rc}"
            sleep 1
            return ${rc}
        fi
        wd_logger 1 "'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' has checked and spawned the wav file recorder"
    fi

    ### If the wav file is created from a Kiwi by kiwirecorder.py, then its wav files are stored in the same directory as decoding, i.e. /dev/shm/recording.d/KIWI_0/20/
    ### If the wav file is createed by pcmrecorder from a KA9Q-radio server, There is one instance of the KA9Q stream recorder which outputs all wav files from the stream in the parent directory, i.e. /dev/shm/recording.d/KA9Q_0/
    local wav_recording_dir=$(get_recording_dir_path ${receiver_name} ${receiver_band})

    ### Kiwirecorder.py and pcmrecordder create files with the same name format
    local band_freq_hz=$( get_wspr_band_freq_hz ${receiver_band} )
    local wav_file_regex="*Z_${band_freq_hz}_*.wav"

    wd_logger 2 "Starting 'while (( \${#return_list[@]} == 0 )); do ...'."
    local wait_for_newest_file_to_close="no"
    local return_list=()
    while (( ${#return_list[@]} == 0 )); do
        ### Get a list of all wav files for this band
        wd_logger 1 "Get new find_files_list[] by running 'find ${wav_recording_dir} -maxdepth 1 -name '${wav_file_regex}'"
        local find_output
        find_output=$( find ${wav_recording_dir} -maxdepth 1 -name "${wav_file_regex}" 2>&1 )
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: find ${wav_recording_dir} -maxdepth 1 -name ${wav_file_regex}:\n${find_output}"
            sleep 2
            continue
        fi
        local find_files_list=()
        mapfile -t find_files_list < <( sort -r <<< "${find_output}" )
        if (( ${#find_files_list[@]} < 2 )); then
            wd_logger 2 "Found only ${#find_files_list[@]} wav files.  Check for open *wav.tmp files"
            wait_until_newest_tmp_file_is_closed ${wav_recording_dir} "${wav_file_regex}" ${receiver_name} ${receiver_band}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: wait_until_newest_tmp_file_is_closed() found no *tmp file, so make sure pcmrecord is running"
                spawn_wav_recording_daemon ${receiver_name} ${receiver_band}
                rc=$? ; if (( rc == WD_RECORDER_RADIOD_DOWN_RC )); then
                    wd_logger 2 "The radiod for ${receiver_name} is not running; wait a minute before checking for wav files again"
                    wd_sleep 50
                elif (( rc )); then
                    wd_logger 1 "ERROR: 'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' => ${rc}"
                else
                    wd_logger 1 "'spawn_wav_recording_daemon ${receiver_name} ${receiver_band}' has checked and spawned the wav file recorder.  So sleep 10 and check again"
                fi
            else
                wd_logger 1 "Done waiting.  So sleep 10 and check again"
            fi
            sleep 10
            continue
        fi
        ### There is at least one file on the list
        wd_logger 1 "find_files_list[] has ${#find_files_list[@]} entries: ${find_files_list[*]##*/}"

        local newest_file_name=${find_files_list[0]}

        if [[ ${wait_for_newest_file_to_close} == "yes" ]]; then
            ### We previously found a list but couldn't create a return_list[], so wait until the newest file is closed before checking again
            wd_logger 1 "wait_for_newest_file_to_close=${wait_for_newest_file_to_close}, so wait for newest wav.tmp to clcose"
            wait_until_newest_tmp_file_is_closed ${wav_recording_dir} "${wav_file_regex}" ${receiver_name} ${receiver_band}
            wd_logger 2 "Done waiting.  So check for newest *.wav file to be closed"
            wd_logger 2 "Waiting for ${WAIT_FOR_FILE_TO_CLOSE_SECONDS-65} seconds for the newest file ${newest_file_name} to be closed or not written to for ${KIWIRECORDER_WRITE_IS_FINISHED_SECONDS-2} seconds"
            file_is_closed_or_last_write_was_seconds_ago ${newest_file_name}  ${WAIT_FOR_FILE_TO_CLOSE_SECONDS-65}  ${KIWIRECORDER_WRITE_IS_FINISHED_SECONDS-2}
            wd_logger 2 "After waiting for the newest file ${newest_file_name} to be closed, cancel wait_for_newest_file_to_close and check again"
            wait_for_newest_file_to_close="no"
            sleep 1
            continue
        fi

        if file_is_open ${newest_file_name} ${KIWIRECORDER_WRITE_IS_FINISHED_SECONDS-2} ; then
            wd_logger 2 "The newest file ${newest_file_name##*/} in the list of ${#find_files_list[@]} files is open, so remove it from find_files_list[]"
            find_files_list=( ${find_files_list[@]:1} )
            wd_logger 2 "There are now ${#find_files_list[@]} elements in find_files_list[@]"
            if (( ${#find_files_list[@]} < 1 )); then
                wd_logger 2 "There are no closed files on the list, so leave it to the next block of code to sleep until it is closed"
            fi
        fi
        wd_logger 2 "After removing any open files from the find_files_list[], there are now ${#find_files_list[@]} closed files: ${find_files_list[*]##*/}"

        if (( ${#find_files_list[@]} <= 2 )); then
            wd_logger 1 "Found only ${#find_files_list[@]} closed wav files in ${wav_recording_dir}, so wait until the newest (minute '$(minute_from_filename ${newest_file_name})') file ${newest_file_name##*/} is not being written"
            if file_is_closed_or_last_write_was_seconds_ago ${newest_file_name}  ${WAIT_FOR_FILE_TO_CLOSE_SECONDS-65} ${KIWIRECORDER_WRITE_IS_FINISHED_SECONDS-2}; then
                wd_logger 1 "' ${newest_file_name}' is closed, so start search for files again"
                sleep 1
            else
                wd_logger 1 "ERROR: 'file_is_closed_or_last_write_was_seconds_ago ${newest_file_name} ${WAIT_FOR_FILE_TO_CLOSE_SECONDS-65} ${KIWIRECORDER_WRITE_IS_FINISHED_SECONDS-2}' => $?.  So sleep 1 and start search againi"
                sleep 1
            fi
            continue
        fi

        ### ${#find_files_list[@]} has 2 or more closed files in it list
        ### [0] is newest file

        ### Cleanup the file list so that it contains only a contiguous list of files, each starting one minute later than the previous file
        local find_files_count=${#find_files_list[@]}
        wd_logger 2 "The 'find' command found ${find_files_count} closed wav files in '${wav_recording_dir}': '${find_files_list[*]##*/}'"
        wd_logger 2 "Removing any files in the list which preceed any gap"

        local last_file_name="${find_files_list[0]}"
        local checked_files_list=( ${last_file_name} )
        local index
        for (( index = 1; index < ${#find_files_list[@]}; ++index )); do
            local checking_file_name=${find_files_list[index]}

            ### pcmrecord names some the files to second 59 aor second 61.  Rename those files to the nearest second 0
            local adjusted_file_name
            adjust_file_named_59_seconds_to_nearest_minute  "adjusted_file_name" "${checking_file_name}"
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'adjust_file_named_59_seconds_to_nearest_minute  'adjusted_file_name' '${checking_file_name}' => ${rc}"
                continue
            fi
            if [[ "${adjusted_file_name}" != "${checking_file_name}" ]]; then
                wd_logger 1 "File ${checking_file_name} was renamed to ${adjusted_file_name}"
                find_files_list[index]="${adjusted_file_name}"
                checking_file_name="${adjusted_file_name}"
            fi

            ### A recorder (re)started part way through a minute, e.g. kiwirecorder after a WD restart, writes a short first file named for that second, e.g. 20261119T182507Z_10138700_usb.wav
            ### Such a partial file must not join a 2/5/15/30 minute window: the windows then start on the wrong minute and WSPR decodes return no spots. So treat it like a gap
            local checking_file_base_name=${checking_file_name##*/}
            local checking_file_seconds_offset=$(( 10#${checking_file_base_name:13:2} ))
            if (( checking_file_seconds_offset > 30 )); then
                checking_file_seconds_offset=$(( 60 - checking_file_seconds_offset ))
            fi
            if (( checking_file_seconds_offset > WAV_FILE_NAME_MAX_SECONDS_OFFSET )); then
                local flush_files_list=( ${find_files_list[@]:index} )
                wd_logger 1 "Flushing the partial wav file ${checking_file_name##*/}, which is named ${checking_file_seconds_offset} seconds away from a minute boundary, and the ${#flush_files_list[@]} files which are older than it: ${flush_files_list[*]##*/}"
                wd_rm ${flush_files_list[@]}
                break
            fi

            wd_logger 2 "Checking that index=${index} with file ${checking_file_name##*/} is one minute older than ${last_file_name##*/}"
            
            ### Checking the write times of the wav files differ by between 59 and 61 seconds
            local checking_file_epoch=$(epoch_from_filename ${checking_file_name})
            local last_file_epoch=$(epoch_from_filename ${last_file_name})
            wd_logger 2 "Checking that the filename time of ${checking_file_name##*/} with epoch ${checking_file_epoch} is about one minute older than filename time  ${last_file_name##*/} of the next file with epoch ${last_file_epoch}"

            if (( checking_file_epoch > last_file_epoch )); then
                ### This file's epoch is newer rather than the expected one minute older than the previous file in the list, so flush it and any subsequent files in the list
                local flush_files_list=( ${find_files_list[@]:index} )
                wd_logger 1 "ERROR: at index ${index} unexpected that the checking file ${checking_file_name##*/} epoch ${checking_file_epoch} is newer than the last file ${last_file_name##*/} epoch ${last_file_epoch}"
                wd_logger 1 "ERROR: So flush it and all the rest of the ${#flush_files_list[@]} files in the rest of the find_fileslist[]: ${flush_files_list[@]##*/}"
                wd_rm ${flush_files_list[@]}
                wd_logger 1 "ERROR: After flushing the ${#flush_files_list[@]} files after the gap, we are finished checking the list and left with ${#checked_files_list[@]} contiguous files"
                break
            fi
            local write_epoch_gap=$(( last_file_epoch - checking_file_epoch ))
            if (( write_epoch_gap == 60  )); then
                wd_logger 2 "Accepting a file ${checking_file_name##*/} which has an expected gap of ${write_epoch_gap} seconds after the previous file ${last_file_name##*/}"
            else
                ### The difference between files' epoch is not the expected one minute
                if (( write_epoch_gap >= MIN_ACCEPTED_GAP && write_epoch_gap <= MAX_ACCEPTED_GAP )); then
                    if (( write_epoch_gap >= 59 &&  write_epoch_gap <= 61 )); then
                        wd_logger 2 "Accepting a file ${checking_file_name##*/} which has a commonly found gap of ${write_epoch_gap} seconds after the previous file ${last_file_name##*/}"
                    else
                        wd_logger 1 "Accepting a file ${checking_file_name##*/} which has a uncommon gap of ${write_epoch_gap} seconds after the previous file ${last_file_name##*/}"
                    fi
                 else
                     local flush_files_list=( ${find_files_list[@]:index} )
                     wd_logger 1 "ERROR: At index ${index} found a too large gap of ${write_epoch_gap} seconds between ${checking_file_name##*/} and the previous (newer) file ${last_file_name##*/}"
                     wd_logger 1 "ERROR: So flush ${checking_file_name##*/} and all the rest of the ${#flush_files_list[@]} files in find_fileslist[]: ${flush_files_list[*]##*/}"
                     wd_rm ${flush_files_list[@]}
                     wd_logger 1 "ERROR: After flushing the ${#flush_files_list[@]} files after the gap, we are finished checking the list and left with ${#checked_files_list[@]} contiguous files"
                     break
                fi
            fi

            wd_logger 2 "Adding the checked File ${checking_file_name##*/} to the checked_files_list[] since it's write time preceeds ${last_file_name##*/} by between 59 and 61 seconds"
            last_file_name=${checking_file_name}
            checked_files_list=( ${checking_file_name} ${checked_files_list[@]} ) 
        done          ### Checking the find_files_list[] and creating a list of 2 or more contiguous files

        ### We should have a clean/contiguous list of wav files
        local checked_files_count=${#checked_files_list[@]}
        if (( checked_files_count != find_files_count )); then
            wd_logger 1 "'find' returned a list of ${find_files_count}, but only the last ${checked_files_count} were contiguous one minute long files"
        fi
        if (( checked_files_count < 2 )); then
            wd_logger 1 "After checking found only ${checked_files_count} files, so search again"
            sleep 1
            continue
        fi

        ### We have a list of 2 or more contiguous files.  checked_files_list[0] is the oldest, checked_files_list[-1] the newest
        ### See if any previously unreported list of 2/5/15/30 minute files can be found in this list

       ### For each 2/5/15/30 minute wav file we have been asked to return, serach for earliest run of one minute wav files which satisfy the needed run of needed minute wav files
       local epoch_of_oldest_checked_file=$( epoch_from_filename ${checked_files_list[0]} ) ## instead of stat --format=%Y  ${checked_files_list[0]} )
       epoch_of_oldest_checked_file=$(( (epoch_of_oldest_checked_file + 30) / 60 * 60 ))     ### A file named for second 59 or 01 belongs to the nearest minute.  Unrounded, the '/ 60' index math below can land a window on the wrong minute
       local minute_of_oldest_checked_file
       minute_of_oldest_checked_file=${checked_files_list[0]##*/}
       minute_of_oldest_checked_file=${minute_of_oldest_checked_file:11:2}
       local epoch_of_newest_checked_file=$( epoch_from_filename ${checked_files_list[-1]} )  ## instead of stat --format=%Y ${checked_files_list[-1]} )
       local minute_of_newest_checked_file
       minute_of_newest_checked_file=${checked_files_list[-1]##*/}
       minute_of_newest_checked_file=${minute_of_newest_checked_file:11:2}
       local index_of_last_file_in_checked_files_list=$(( ${#checked_files_list[@]} - 1 ))

       wd_logger 2 "Found ${#checked_files_list[@]} contiguous and closed files starting at minute ${minute_of_oldest_checked_file} and ending at minute ${minute_of_newest_checked_file}"

       local seconds_in_wspr_pkt
       for seconds_in_wspr_pkt in ${target_seconds_list[@]} ; do
           local minutes_in_wspr_pkt=$(( seconds_in_wspr_pkt / 60 ))
           local seconds_into_wspr_pkt_of_oldest_checked_file=$(( epoch_of_oldest_checked_file % seconds_in_wspr_pkt ))
           local pkt_number_of_oldest_checked_file_in_wspsr_pkt_of_this_length=$(( seconds_into_wspr_pkt_of_oldest_checked_file / 60 ))

           wd_logger 2 "============== Checked_files_list[0] contains ${#checked_files_list[@]} elements, the first of which is the minute ${pkt_number_of_oldest_checked_file_in_wspsr_pkt_of_this_length} of a ${minutes_in_wspr_pkt} minute long WSPR packet"

           ### Check to see if we have returned some of these files in a previous call to this function
           ### The '-secs'  files contain the name of the first file of a complete ${seconds_in_wspr_pkt} wav file which was previously reporeted
           local index_of_first_minute_of_wspr_pkt
           local wav_checked_pkt_sec_list=( $(  find ${wav_recording_dir} -maxdepth 1 -type f -name "${wav_file_regex}.${seconds_in_wspr_pkt}-secs" 2>find.stderr | sort -r  ) ) 
           local epoch_of_previously_reported_wspr_pkt
           local epoch_of_pkt_we_want
           if (( ${#wav_checked_pkt_sec_list[@]} > 0 )); then
               if (( ${#wav_checked_pkt_sec_list[@]} > 1 )); then
                   wd_logger 2 "Flushing the $(( ${#wav_checked_pkt_sec_list[@]} - 1 )) no longer needed 'pkt has been returned' files: ${wav_checked_pkt_sec_list[@]:1}"
                   wd_rm ${wav_checked_pkt_sec_list[@]:1}
               fi
               epoch_of_previously_reported_wspr_pkt=$( epoch_from_filename ${wav_checked_pkt_sec_list[0]} )
               epoch_of_previously_reported_wspr_pkt=$(( (epoch_of_previously_reported_wspr_pkt + 30) / 60 * 60 ))
               epoch_of_pkt_we_want=$(( epoch_of_previously_reported_wspr_pkt + seconds_in_wspr_pkt ))
               if (( epoch_of_pkt_we_want % seconds_in_wspr_pkt )); then
                   ### A misaligned marker left by an older WD.  Move on to the next aligned packet rather than flushing the marker, which would re-decode every older window still on disk
                   epoch_of_pkt_we_want=$(( (epoch_of_pkt_we_want / seconds_in_wspr_pkt + 1) * seconds_in_wspr_pkt ))
                   wd_logger 1 "ERROR: the 'pkt has been returned' file ${wav_checked_pkt_sec_list[0]##*/} is not on a minute which is a multiple of ${minutes_in_wspr_pkt}, so the next ${minutes_in_wspr_pkt} minute packet will start at the aligned $(TZ=UTC printf "%(%H:%MZ)T" ${epoch_of_pkt_we_want})"
               fi
               if (( epoch_of_previously_reported_wspr_pkt < epoch_of_oldest_checked_file )); then
                   wd_logger 1 "ERROR: Flushing wav_checked_pkt_sec_list[0]=${wav_checked_pkt_sec_list[0]##*/} since it is older than the oldest checked_files_list[-1]=${checked_files_list[-1]##*/}"
                   wd_rm ${wav_checked_pkt_sec_list[0]}
                   wav_checked_pkt_sec_list=()
               fi
           fi
           if (( ${#wav_checked_pkt_sec_list[@]} == 0 )); then
               ### There is no previosuly reported wspr pkt of this length,  Check to see if a complete wspr pkt starts and ends in the filled 
               index_of_first_minute_of_wspr_pkt=$(( (minutes_in_wspr_pkt - pkt_number_of_oldest_checked_file_in_wspsr_pkt_of_this_length) % minutes_in_wspr_pkt ))   ### but this index may not be in checked_files_list[]
               if (( index_of_first_minute_of_wspr_pkt < 0 )); then
                   wd_logger 1 "ERROR: index_of_first_minute_of_wspr_pkt=${index_of_first_minute_of_wspr_pkt} is< 0 which is an invalid index. So skip to check for next packet length "
                   continue
               fi
           else
               ### There was a previously reported wspr pkt for this pkt length
               local seconds_after_oldest_check_file=$(( epoch_of_pkt_we_want - epoch_of_oldest_checked_file ))
               index_of_first_minute_of_wspr_pkt=$(( seconds_after_oldest_check_file / 60 ))
               if (( index_of_first_minute_of_wspr_pkt < 0 )); then
                   wd_logger 1 "ERROR: got invalid index after starting from time of last reported pkt which was saved in file  ${wav_checked_pkt_sec_list[0]##*/}"
                   wd_logger 1 "ERROR:  index_of_first_minute_of_wspr_pkt=${index_of_first_minute_of_wspr_pkt} epoch_of_previously_reported_wspr_pkt=${epoch_of_previously_reported_wspr_pkt} from ${wav_checked_pkt_sec_list[0]}"
                   wd_logger 1 "ERROR:  started with epoch_of_previously_reported_wspr_pkt=${epoch_of_previously_reported_wspr_pkt} of ${wav_checked_pkt_sec_list[0]}"
                   wd_logger 1 "ERROR:  so the epoch of the first file we want is ${seconds_after_oldest_check_file} seconds after the epoch_of_previously_reported_wspr_pkt"
                   wd_logger 1 "ERROR:  so the first file we want will be checked_files_list[${index_of_first_minute_of_wspr_pkt}]"
                   sleep 10
                   continue
               fi
           fi
          if (( index_of_first_minute_of_wspr_pkt >= ${#checked_files_list[@]} )); then
               wd_logger 2 "Can't find the first minute of this ${minutes_in_wspr_pkt} minute wspr pkt which would be in checked_files_list[${index_of_first_minute_of_wspr_pkt}] because that is beyond the last element [$(( ${#checked_files_list[@]} - 1 ))]"
               continue
           fi
           local index_of_last_minute_of_wspr_pkt
           index_of_last_minute_of_wspr_pkt=$(( index_of_first_minute_of_wspr_pkt + minutes_in_wspr_pkt - 1 ))                            ### even if that index is valid, this one may not
           if (( index_of_last_minute_of_wspr_pkt >= ${#checked_files_list[@]} )); then
               wd_logger 2 "First minute of this ${minutes_in_wspr_pkt} minute wspr pkt is in checked_files_list[${index_of_first_minute_of_wspr_pkt}], but the last wanted element [${index_of_last_minute_of_wspr_pkt}] is beyond the last element [$(( ${#checked_files_list[@]} - 1 ))]"
               continue
           fi
           ### WSPR and FST4W packets start on a minute which is a multiple of the packet length, i.e. an even minute for W2/F2.  Never return a window which starts on any other minute
           local epoch_of_first_minute_of_wspr_pkt=$( epoch_from_filename ${checked_files_list[${index_of_first_minute_of_wspr_pkt}]} )
           epoch_of_first_minute_of_wspr_pkt=$(( (epoch_of_first_minute_of_wspr_pkt + 30) / 60 * 60 ))
           if (( epoch_of_first_minute_of_wspr_pkt % seconds_in_wspr_pkt )); then
               wd_logger 1 "ERROR: rejecting the ${minutes_in_wspr_pkt} minute window which would start with ${checked_files_list[${index_of_first_minute_of_wspr_pkt}]##*/}, since that is not on a minute which is a multiple of ${minutes_in_wspr_pkt}"
               if (( ${#wav_checked_pkt_sec_list[@]} > 0 )); then
                   wd_logger 1 "ERROR: flushing the misaligned 'pkt has been returned' file ${wav_checked_pkt_sec_list[0]##*/} so the next search starts on an aligned minute"
                   wd_rm ${wav_checked_pkt_sec_list[0]}
               fi
               continue
           fi
           wd_logger 2 "In checked_files_list[${#checked_files_list[@]}] we Found a complete ${minutes_in_wspr_pkt} minute wspr packet which starts at checked_files_list[${index_of_first_minute_of_wspr_pkt}] and ends at checked_files_list[${index_of_last_minute_of_wspr_pkt}]"

           if (( seconds_in_wspr_pkt == ${target_seconds_list[-1]} )) ; then
               wd_logger 2 "We have found a complete set of minute files for the longest wspr packet we seek, a ${seconds_in_wspr_pkt} second packet, which starts at checked_files_list[${index_of_first_minute_of_wspr_pkt}] and ends at checked_files_list[${index_of_last_minute_of_wspr_pkt}], so we can flush checked_files_list[0:${index_of_first_minute_of_wspr_pkt}]"
               wd_rm ${checked_files_list[@]:0:${index_of_first_minute_of_wspr_pkt}} 
           fi

           local comma_seperated_file_list_of_minute_checked_files=$( IFS=, ; echo -n "${checked_files_list[*]:${index_of_first_minute_of_wspr_pkt}:${minutes_in_wspr_pkt}}" )
           local add_to_return_list="${seconds_in_wspr_pkt}:${comma_seperated_file_list_of_minute_checked_files}"
           wd_logger 2 "The checked_files_list[] file ${checked_files_list[${index_of_first_minute_of_wspr_pkt}]##*/} file at index ${index_of_first_minute_of_wspr_pkt} is the start of a full ${minutes_in_wspr_pkt} minute WSPR pkt, so add '${add_to_return_list}' to the return list"
           return_list+=( ${add_to_return_list} )

           local wav_list_returned_file=${checked_files_list[${index_of_first_minute_of_wspr_pkt}]}.${seconds_in_wspr_pkt}-secs
           touch -r ${checked_files_list[${index_of_first_minute_of_wspr_pkt}]} ${wav_list_returned_file}
           wd_logger 2 "Created '${wav_list_returned_file##*/}' so we won't again return this list of wav files which make up this wspr pkt"
       done       ### with search for all the different wspr wav file lengths
       if (( ${#return_list[@]} == 0 )); then
           wd_logger 2 "return_list[] is empty, so go back to top of this search and wait for newest open file to be closed, then check again"
           wait_for_newest_file_to_close="yes"
       fi
   done

   wd_logger 2 "Returning ${#return_list[@]} wspr pkt lists: '${return_list[*]}'\n"
   eval ${return_variable_name}=\"${return_list[*]}\"
   return 0
}

function flush_or_archive_checked_wav_files() {
    local wav_archive_dir=$1
    local wav_file_list=( ${@:2} )     ### Get list of variable number of arguments from $2 to last argument
    local config_archive_raw_wav_files
    local rc

    wd_logger 1 "wav_archive_dir=${wav_archive_dir}, rm or archive: ${wav_file_list[*]}"

    get_config_file_variable config_archive_raw_wav_files "ARCHIVE_RAW_WAV_FILES"
    if [[  "${config_archive_raw_wav_files}" != "yes" && -f "archive-raw-wav-files" ]]; then
        wd_logger 1 "Found file 'archive-raw-wav-file', so save this raw file"
        config_archive_raw_wav_files="yes"
    fi
    if [[ "${config_archive_raw_wav_files}" != "yes" ]]; then
        wd_rm ${wav_file_list[@]}
        rc=$? ; if (( rc )); then
            wd_logger 1 "ERROR: Failed flushing old checked_lists_list[]: 'wd_rum ${wav_file_list[*]}' => ${rc}"
        fi
        return ${rc}
    else
        local rrc=0
        local raw_wav_file
        for raw_wav_file in ${wav_file_list[@]} ; do
            archive_wav_file ${raw_wav_file} ${receiver_name} ${receiver_band}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'archive_wav_file ${raw_wav_file} ${receiver_name} ${receiver_band}' => $?"
                rrc=${rc}
            else
                wd_logger 1 "INFO: Archived wav file ${raw_wav_file}"
            fi
        done
        if (( rrc )); then
            wd_logger 1 "ERROR: 'archive_wav_file ...' failed one or more times=> ${rrc}"
        else
            wd_logger 1 "INFO: Archived all wav files"
        fi
        return ${rrc}
    fi
}


### Called by the decoding_daemon() to create an enhanced_spot file from the output of ALL_WSPR.TXT
### That enhanced_spot file is then posted to the subdirectory where the posting_daemon will process it (and other enhanced_spot files if this receiver is part of a MERGEd group)

### For future reference, here is the output lines in  ALL_WSPR.TXT taken from the wsjt-x 2.1-2 source code:
# In WSJT-x v 2.2+, the wsprd decoder was enhanced.  That new wsprd can be detected because it outputs 17 fields to each line of ALL_WSPR.TXT
#    fprintf(fall_wspr,    "%6s    %4s    %3.0f    %5.2f    %11.7f    %-22s            %2d    %5.2f     %2d        %2d     %4d        %2d        %3d        %5u    %5d \n",
#                         date,   time,  snr,     dt,      freq,     message, (int)drift,    sync, ipass+1, blocksize, jitter, decodetype, nhardmin, cycles/81, metric);

declare  FIELD_COUNT_DECODE_LINE_WITH_GRID=19                                              ### wsprd v2.2 adds two fields and we have added the 'upload to wsprnet.org' field, so lines with a GRID will have 17 + 1 + 2 noise level fields.  V3.x added spot_mode to the end of each line
declare  FIELD_COUNT_DECODE_LINE_WITHOUT_GRID=$((FIELD_COUNT_DECODE_LINE_WITH_GRID - 1))   ### Lines without a GRID will have one fewer field

function create_enhanced_spots_file_and_queue_to_posting_daemon () {
    local real_receiver_wspr_spots_file=$1              ### file with the new spot lines found in ALL_WSPR.TXT
    local spot_file_date=$2                             ### These are prepended to the output file name
    local spot_file_time=$3
    local wspr_cycle_rms_noise=$4                       ### The following fields are the same for every spot in the wspr cycle
    local wspr_cycle_fft_noise=$5
    local wspr_cycle_kiwi_overloads_count=$6
    local real_receiver_call_sign=$7                    ### For real receivers, these are taken from the conf file line
    local real_receiver_grid=$8                         ### But for MERGEd receivers, the posting daemon will change them to the call+grid of the MERGEd receiver
    local freq_adj_mhz=$9
    local proxy_upload_this_spot=0    ### This is the last field of the enhanced_spot line. If ${SIGNAL_LEVEL_UPLOAD} == "proxy" AND this is the only spot (or best spot among a MERGEd group), 
                                      ### then the posting daemon will modify this last field to '1' to signal to the upload_server to forward this spot to wsprnet.org
    local cached_spots_file_name="${spot_file_date}_${spot_file_time}_spots.txt"

    if grep -q "<...>" ${real_receiver_wspr_spots_file} ; then
        grep -v "<...>" ${real_receiver_wspr_spots_file} > no_unknown_type3_spots.txt
        wd_logger 1 "Posting 'no_unknown_type3_spots.txt' since found '<...>' calls in ${real_receiver_wspr_spots_file}"
        real_receiver_wspr_spots_file=no_unknown_type3_spots.txt
    fi

    if [[ ! ${REMOVE_WD_DUP_SPOTS-yes} =~ [Yy][Ee][Ss] ]]; then
        wd_logger 1 "WD is configured to record duplicate spots, so skip duplicate removal"
    else
        local spot_count=$(wc -l < ${real_receiver_wspr_spots_file} )
        local tx_calls=$( awk '{print $6}' ${real_receiver_wspr_spots_file} | sort -u )
        local tx_calls_list=( ${tx_calls} )
        if [[ ${#tx_calls_list[@]} -eq ${spot_count} ]]; then
            wd_logger 1 "Found no dup spots among the ${#tx_calls_list[@]} spots in ${real_receiver_wspr_spots_file}, so record all the spots"
        else
            local no_dups_spot_file=${real_receiver_wspr_spots_file}.nodups
            > ${no_dups_spot_file}
            wd_logger 1 "Found some dup spots in ${real_receiver_wspr_spots_file} since the spot_count=${spot_count} is greater than the number of calls #tx_calls_list[@]=${#tx_calls_list[@]} "
            local tx_call
            for tx_call in ${tx_calls_list[@]} ; do
                grep "${tx_call}" ${real_receiver_wspr_spots_file} > spot_lines.txt
                if [[ $(wc -l < spot_lines.txt) -eq 1 ]]; then
                    ### There is only one spot line for this call, so there can be no duplicate lines
                    wd_logger 2 "There is only one spot line for call ${tx_call}, so queue it for posting"
                    cat spot_lines.txt >> ${no_dups_spot_file}
                else
                    ### There are more than one spot line, but the duplicates could be from the same TX sending in different modes
                    local modes_list=($( awk  '{print $NF}' spot_lines.txt | sort -u ) )   ## last field is the mode of the spot
                    wd_logger 1 "Found ${#modes_list[@]} spot lines for tx_call=${tx_call}:\n$(< spot_lines.txt)\nSo for each spot mode in modes_list=${modes_list[*]} adding only the spot line with the best SNR"
                    > add_spot_lines.txt
                    for mode in ${modes_list[@]}; do
                        ### The spot mode is the last field in the spot line
                        grep " ${mode}\$" spot_lines.txt | sort -k 3,3n | tail -n 1 > best_spot_line.txt 
                        wd_logger 1 "For mode ${mode} adding only this spot line which has the best SNR:\n$( < best_spot_line.txt)"
                        cat best_spot_line.txt >> add_spot_lines.txt
                    done
                    cat add_spot_lines.txt >> ${no_dups_spot_file}
                fi
            done
            sort -k 5,5n ${no_dups_spot_file} > no_dup_spots.txt   ### sort by frequency
            wd_logger 2 "Posting the newly created 'no_dup_spots.txt' which differs from ${real_receiver_wspr_spots_file}:\n$(diff ${real_receiver_wspr_spots_file} no_dup_spots.txt)"
            real_receiver_wspr_spots_file=no_dup_spots.txt
        fi
    fi

    wd_logger 2 "Enhance the spot lines from ALL_WSPR_TXT in ${real_receiver_wspr_spots_file} into ${cached_spots_file_name}"
    > ${cached_spots_file_name}         ### truncates or creates a zero length file
    local spot_line
    while read spot_line ; do
        local spot_line_list=(${spot_line/,/})         
        local spot_line_list_count=${#spot_line_list[@]}
        if [[ ${spot_line_list_count} -ne  ${FIELD_COUNT_DECODE_LINE_WITH_GRID} && ${spot_line_list_count} -ne ${FIELD_COUNT_DECODE_LINE_WITHOUT_GRID} ]]; then
            wd_logger 1 "ERROR: input spot line has ${spot_line_list_count} fields instead of the expected  ${FIELD_COUNT_DECODE_LINE_WITH_GRID} or ${FIELD_COUNT_DECODE_LINE_WITHOUT_GRID} fields"
            continue
        fi
        wd_logger 2 "Creating an enhanced spot line from file ${real_receiver_wspr_spots_file} which has ${spot_line_list_count} fields and store them in ${cached_spots_file_name}:\n${spot_line}"

        wd_logger 2 "Extracting fields from the spot line and assigning them to their associated bash variables"
        ### Name of the fields in their order on the input line
        local input_spot_field_name_list=(spot_date spot_time spot_snr spot_dt spot_freq spot_call spot_grid \
                                          spot_pwr spot_drift spot_sync_quality spot_ipass spot_blocksize spot_jitter spot_decodetype  spot_nhardmin spot_cycles spot_metric spot_spreading spot_pkt_mode)
        local input_spot_grid_field_index=6
        local input_spot_field_name_list_count=${#input_spot_field_name_list[@]}
        local type1_field_count=${input_spot_field_name_list_count}
        local type3_field_count=$(( ${type1_field_count} - 1 ))
        if [[ ${spot_line_list_count} -eq ${type1_field_count} ]]; then
            wd_logger 2 "Found a spot line with the normal ${type1_field_count} fields of a type 1 spot"
        elif [[ ${spot_line_list_count} -eq ${type3_field_count} ]]; then
            wd_logger 1 "Found a spot line with the normal ${type3_field_count} fields of a type 3 spot"
        else
            wd_logger 1 "ERROR: Found a spot line with ${spot_line_list_count} fields, not the expected ${type1_field_count} type 1 or ${type3_field_count} type 3 fields"
        fi

        ### Assign the field values to their associated bash variables
        local i
        local j=0
        for (( i = 0; i <  ${spot_line_list_count}; ++i )) ; do
            local field_name="${input_spot_field_name_list[i]}"
            wd_logger 2 "Checking field ${field_name} found at index ${i}"
            if [[ ${i} == ${input_spot_grid_field_index} && ${spot_line_list_count} == ${FIELD_COUNT_DECODE_LINE_WITHOUT_GRID} ]]; then
                wd_logger 1 "This spot line contains no GRID, so assign it the value 'none'"
                eval ${field_name}="none"
            else
                local field_value=${spot_line_list[${j}]}
                eval ${field_name}=\${field_value}
                wd_logger 2 "Assigned input field value ${field_value} to variable ${field_name}"
                (( ++j ))
            fi
        done

        if [[ ${freq_adj_mhz} != "0" ]]; then
            local adj_spot_freq=$( echo "scale=9; ${spot_freq} + ${freq_adj_mhz} " | bc )
            wd_logger 2 "Adjusting spot freqency by ${freq_adj_mhz} MHz from ${spot_freq} to ${adj_spot_freq}"
            spot_freq=${adj_spot_freq}
        else
            wd_logger 3 "Not adjusting spot frequency ${spot_freq}"
        fi

        ### AI6VN 21 Nov 2023      add spot-sopreading to WSP=R-2 lines and copy that speading in hertz * 1000 into the metric field, then remove anty leading 0s with the 10#
        local spreading_metric=$(( 10#${spot_spreading##*.} ))   ### Instead of performing a floatin gpoint *1000.0 with 'bc', just chop off the leading 'N.' 
        wd_logger 2 "Overwrite the metric fiele value field value ${spot_metric} with 1000 * the spreading value ${spot_spreading}. So spot_metric becomes  ${spreading_metric}"
        spot_metric=${spreading_metric}

        ### G3ZIL April 2020 V1    add azi to each spot line
        wd_logger 2 "'add_derived ${spot_grid} ${real_receiver_grid} ${spot_freq}'"
        add_derived ${spot_grid} ${real_receiver_grid} ${spot_freq}
        if [[ ! -f ${DERIVED_ADDED_FILE} ]] ; then
            wd_logger 2 "spots.txt ${DERIVED_ADDED_FILE} file not found"
            return 1
        fi
        local derived_fields=$(cat ${DERIVED_ADDED_FILE} | tr -d '\r')
        derived_fields=${derived_fields//,/ }   ### Strip out the ,s
        local  derived_field_list=( ${derived_fields} )
        wd_logger 2 "derived_fields='${derived_fields}'"

        local derived_veriables_list=( band km rx_az rx_lat rx_lon tx_az tx_lat tx_lon v_lat v_lon )
        if [[ ${#derived_field_list[@]} -ne ${#derived_veriables_list[@]} ]]; then
            wd_logger 1 "ERROR: Number of fields in derived_field_list[]=${#derived_field_list[@]} is not equal to the number of bash variables ${#derived_veriables_list[@]} they are being assigned to.  So initialize those variables to 0"
            for variable in ${derived_veriables_list[@]} ]]; do
                ${variable}=0
            done
        fi
        read ${derived_veriables_list[@]} <<< "${derived_fields}"

        if [[ ${spot_date} != ${spot_file_date} ]]; then
            wd_logger 1 "WARNING: the date in spot line ${spot_date} doesn't match the date in the filename: ${spot_file_date}"
        fi
        if [[ ${spot_time} != ${spot_file_time} ]]; then
            wd_logger 1 "WARNING: the time in spot line ${spot_time} doesn't match the time in the filename: ${spot_file_time}"
        fi

        ### We are done gathering data and assigning it to the associated bash variables.
        ### Now print the extended spot format line from the values in those variables.

        ### Output a space-separated line of enhanced spot data.  The first 14 fields are in the same order but with "none" added when the message field with CALL doesn't include a GRID field
        ### Each of these lines should be uploaded to logs.wsprdaemon.org.  If ${SIGNAL_LEVEL_UPLOAD} == "proxy" AND this is the only spot (or best spot among a MERGEd group), then the posting daemon will modify the last field to signal the upload_server to forward this spot to wsprnet.org
        ### The first row of printed variables are taken from the ALL_WSPR.TXT file lines with the 10th field sync_quality moved to field 3 so the line format is a superset of the lines created by WD 2.10
        ### The second row are the values added  by our 'add_derived' Python line
        ### The third row are values taken from WD's  rms_noise, fft_noise, WD.conf call sign and grid, etc.
        # printf "%6s        %4s            %3.2f               %3d     %5.2f         %12.7f         %-14s        %-6s          %2d           %2d         %4d             %4d              %4d             %4d             %2d              %3d             %3d             %2d               %6.1f                   %6.1f            %4d            %6s                %12s                  %5d     %6.1f      %6.1f     %6.1f      %6.1f   %6.1f     %6.1f     %6.1f    %6.1f               %4d                             %4d\n" \
        # field#:  1           2               10                 3         4              5             6           7            8             9          11              12               13              14              15               16             17               18                  19                      20             21            22                   23                   24        25         26        27         28      29        30       31      32                  33                              34    \
        local output_field_name_list=(spot_date spot_time spot_sync_quality spot_snr spot_dt spot_freq spot_call spot_grid \
                                          spot_pwr spot_drift spot_cycles spot_jitter spot_blocksize spot_metric spot_decodetype \
                                          spot_ipass spot_nhardmin spot_pkt_mode wspr_cycle_rms_noise wspr_cycle_fft_noise \
                                          band real_receiver_grid real_receiver_call_sign \
                                          km rx_az  rx_lat  rx_lon tx_az tx_lat tx_lon v_lat v_lon wspr_cycle_kiwi_overloads_count proxy_upload_this_spot)
         local output_field_name_list_count=${#output_field_name_list[@]}

         local output_field_format_string="%6s %4s %5.2f %6.2f %5.2f %14.9f %-14s %-6s %2d %2d %4d %4d %4d %4d %2d %3d %3d %2d %6.1f %6.1f %4d %6s %12s %5d %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f %6.1f %4d %4d"
         local output_field_format_string_list=( ${output_field_format_string} )
         local output_field_format_string_list_count=${#output_field_format_string_list[@]}

         ### It would be even better to verify that the format of the variables' contents match the printf format fields , but this a first layer check
         if [[ ${output_field_format_string_list_count} != ${output_field_name_list_count} ]]; then
             wd_logger 1 "ERROR:  (INTERNAL) output_field_format_string_list_count=${output_field_format_string_list_count} != output_field_name_list_count=${output_field_name_list_count}"
             exit 1
         fi

         ###  Create the list of values which will be passed to printf
         local printf_values_list=()
         local i
         for (( i=0; i < ${output_field_name_list_count}; ++i )) ; do
             local field_name=${output_field_name_list[i]}
             local field_value
             if false && [[ -z ${!field_name+} ]]; then
                 wd_logger 1 "ERROR: there is no field name at output_field_name_list[${i}]"
                 field_value="0"
             else
                 field_value="${!field_name}"
                 wd_logger 2 "Output value for field '${field_name}' with expected format '${output_field_format_string_list[i]}' = ${field_value}"
                 if ! printf ${output_field_format_string_list[i]} ${field_value} >& printf.log ; then
                     wd_logger 1 "ERROR: for field ${i}:, 'printf ${output_field_format_string_list[i]} ${field_value}' returned error $?:$(< printf.log)"
                 fi
             fi
             printf_values_list+=( ${field_value} )
        done
        ### 
        printf "${output_field_format_string}\n" ${printf_values_list[@]}  >> ${cached_spots_file_name}
        rc=$? ; if (( rc )); then
            local printf_error_output_lines=$(printf ${output_field_format_string} ${printf_values_list[@]})
            wd_logger 1 "ERROR: output printf reports error ${rc}:\n printf ${output_field_format_string} ${printf_values_list[@]}:\n ${printf_error_output_lines}"
        fi
    done < ${real_receiver_wspr_spots_file}

    if [[ ! -s ${cached_spots_file_name} ]]; then
        wd_logger 1 "Found no spots to queue, so queuing zero length spot file"
    else
        wd_logger 1 "Created '${cached_spots_file_name}' of size $(wc -c < ${cached_spots_file_name}) which contains $( wc -l < ${cached_spots_file_name}) spots:\n$(< ${cached_spots_file_name})"
    fi

    if grep "<...>" ${cached_spots_file_name} > bad_spots.txt; then
        wd_logger 1 "Removing $(wc -l < bad_spots.txt) bad spot line(s) from upload:\n$(< bad_spots.txt)"
        grep -v  "<...>" ${cached_spots_file_name} > cleaned_spots.txt
        mv cleaned_spots.txt ${cached_spots_file_name}
    fi

    ### Queue the enhanced_spot file we have just created to all of the posting daemons 
    shopt -s nullglob    ### * expands to NULL if there are no .wav wav_file
    local dir
    for dir in ${DECODING_CLIENTS_SUBDIR}/* ; do
        ### The decodes of this receiver/band are copied to one or more posting_subdirs where the posting_daemon will process them for posting to wsprnet.org
        local decoding_client_spot_file_name=${dir}/${cached_spots_file_name}
        if [[ -f ${decoding_client_spot_file_name} ]]; then
            wd_logger 1 "ERROR: file ${decoding_client_spot_file_name} already exists, so dropping this new ${cached_spots_file_name}"
        else
            wd_logger 2 "Creating link from ${cached_spots_file_name} to ${decoding_client_spot_file_name} which is monitored by a posting daemon"
            ln ${cached_spots_file_name} ${decoding_client_spot_file_name}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'ln ${cached_spots_file_name} ${decoding_client_spot_file_name}' => ${rc}"
            fi
        fi
    done
    rm ${cached_spots_file_name}    ### The links will persist until all the posting daemons delete them
    wd_logger 2 "Done creating and queuing '${cached_spots_file_name}'"
}

function get_wsprdaemon_noise_queue_directory()
{
    local __return_directory_name_return_variable=$1
    local receiver_name=$2
    local receiver_band=$3
    local rc

    local receiver_call_grid
    
    receiver_call_grid=$( get_call_grid_from_receiver_name ${receiver_name} )
    rc=$? ;if (( rc )); then
        wd_logger 1 "ERROR: can't find receiver '${receiver_name}"
        return 1
    fi
    ### Linux directory names can't have the '/' character in them which is so common in ham callsigns.  So replace all those '/' with '=' characters which (I am pretty sure) are never legal in call signs
    local call_dir_name=${receiver_call_grid//\//=}
    local noise_directory=${UPLOADS_WSPRDAEMON_NOISE_ROOT_DIR}/${receiver_call_grid}/${receiver_name}/${receiver_band}

    mkdir -p ${noise_directory}
    eval ${__return_directory_name_return_variable}=${noise_directory}

    wd_logger 1 "Noise files from receiver_name=${receiver_name} receiver_band=${receiver_band} will be queued in ${noise_directory}"
    return 0
}

declare KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT="60.0"

declare KA9Q_OUTPUT_DBFS_TARGET="${KA9Q_OUTPUT_DBFS_TARGET--30.0}"                   ### For KA9Q-radio receivers, adjust the channel gain to obtain -15 dbFS in the PCM output stream
declare SOX_OUTPUT_DBFS_TARGET=${SOX_OUTPUT_DBFS_TARGET--10.0}     ### Find the peak RMS level in the last minute wav file and adjust the channel gain so the peak level doesn't overload the next wav file
declare KA9Q_PEAK_LEVEL_SOURCE="${KA9Q_PEAK_LEVEL_SOURCE-WAV}"     ### By default adjust the channel gain from the peak level in the most recent wav file, else use peak level reported by 'metadump'

declare KA9Q_CHANNEL_GAIN_ADJUST_MIN=${KA9Q_CHANNEL_GAIN_ADJUST_MIN-6}               ### Don't adjust if within 6 dB of that level 
declare KA9Q_CHANNEL_GAIN_ADJUST_UP_MAX=${KA9Q_CHANNEL_GAIN_ADJUST_UP_MAX-6}         ### By default increase the channel gain by at most  6 dB at the beginning of each WSPR cycle
declare KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MAX=${KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MAX--10}   ### By default decrease the channel gain by at most 10 dB at the beginning of each WSPR cycle

declare ADC_OVERLOADS_LOG_FILE_NAME="./adc_overloads.log"                            ### Per channel log of overload counts and other SDR information
declare SOX_LOG_FILE="./sox.log"                                                     ### The output of sox goes to this file for log printouts and wav file stats

declare SOX_MAX_PEAK_LEVEL="${SOX_MAX_PEAK_LEVEL--1.0}"                              ### Log an ERROR if sox reports the peak level of the wav file it created is greater than this value

declare GET_PEAK_WAV_SAMPLE_CMD="${WSPRDAEMON_ROOT_DIR}/get-peak-wav-sample.py"     ### A little script created by chatgbt
declare GET_PEAK_WAV_SAMPLE_LOG_FILE="./get-peak-wav-sample.log"                     ### This file should have the peak amplitude in linear and also in dbFS

function is_a_float() {
    local value=$1

    if [[ -z "${value}" ]]; then
        wd_logger 1 "'${value}' is empty, so it can't be a float"
        return 1
    fi
    if ! [[ ${value} =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        wd_logger 1 "'${value}' is not a float or int"
        return 1
    fi
    wd_logger 2 "'${value}' is a float"
    return 0
}

function decoding_daemon() {
    local receiver_name=$1                ### 'real' as opposed to 'merged' receiver
    local receiver_band=${2}
    local receiver_modes_arg=${3}
    local adc_overloads_print_line_count=0                                 ### Used to determine when to print a  header line in the adc_overloads.log file 
    local rc

    local receiver_call
    receiver_call=$( get_receiver_call_from_name ${receiver_name} )
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't find receiver call from '${receiver_name}"
        return 1
    fi

    local receiver_ip_address
    receiver_ip_address=$(get_receiver_ip_from_name ${receiver_name})
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't find receiver IP from '${receiver_name}"
        return 1
    fi

    local receiver_grid
    receiver_grid=$( get_receiver_grid_from_name ${receiver_name} )
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't find receiver grid 'from ${receiver_name}"
        return 1
    fi

    local receiver_freq_khz=$( get_wspr_band_freq_khz ${receiver_band} )
    local receiver_freq_hz=$( echo "scale = 0; ${receiver_freq_khz}*1000.0/1" | bc )

    wd_logger 1 "Given ${receiver_name} ${receiver_band} ${receiver_modes_arg} => receiver_ip_address=${receiver_ip_address}, receiver_call=${receiver_call} receiver_grid=${receiver_grid}, receiver_freq_hz=${receiver_freq_hz}"

    setup_verbosity_traps          ## So we can increment and decrement verbosity without restarting WD

    local receiver_modes
    get_decode_mode_list  receiver_modes ${receiver_modes_arg} ${receiver_band}
    rc=$? ; if (( rc )); then 
        wd_logger 1 "ERROR: 'get_decode_mode_list receiver_modes ${receiver_modes_arg}' => ${rc}"
        return ${rc}
    fi
    ### Put the list of configured decoding modes into the array receiver_modes_list[]
    local receiver_modes_list=( ${receiver_modes//:/ } ) 
    wd_logger 1 "Got a list of ${#receiver_modes_list[*]} modes to be decoded from the wav files: '${receiver_modes_list[*]}'"

    local receiver_maidenhead=$(get_my_maidenhead)

    local rx_khz_offset=$(get_receiver_khz_offset_list_from_name ${receiver_name})    ### used by wsprd
    wd_logger 2 "Setup rx_khz_offset=${rx_khz_offset}"

    ### Store the signal level logs under the ~/wsprdaemon/signal_levels.d/... directory where it won't be lost due to a reboot or power cycle.
    local signal_levels_log_file 
    setup_signal_levels_log_file  signal_levels_log_file ${receiver_name} ${receiver_band} 
    wd_logger 1 "Log signals to '${signal_levels_log_file}'"
    
    ### The noise lines created at the end of each wspr cycle can be queued immediately here for upload to logs.wsprdemon.org
    local wsprdaemon_noise_queue_directory
    get_wsprdaemon_noise_queue_directory  "wsprdaemon_noise_queue_directory" ${receiver_name} ${receiver_band}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: can't get noise file queue directory 'get_wsprdaemon_noise_queue_directory  wsprdaemon_noise_queue_directory ${receiver_name} ${receiver_band}' => ${rc}"
        return ${rc}
    fi
    mkdir -p ${wsprdaemon_noise_queue_directory}
    wd_logger 1 "Queuing wsprdaemon noise files in ${wsprdaemon_noise_queue_directory}"

    local rms_nl_adjust
    local fft_nl_adjust
    calculate_nl_adjustments  rms_nl_adjust fft_nl_adjust ${receiver_band}
    wd_logger 1 "Calculated rms_nl_adjust=${rms_nl_adjust} and fft_nl_adjust=${fft_nl_adjust}"

    local last_adc_overloads_count=-1     ### Remember the count from 2 minutes ago

    # ### Rather than the time and effort for altering the code to work on blocks of 12000 samples to get a 1 Hz quantization Gwynn suggested the alternative is simple scaling: multiply reported frequency for out-of-the-box GPS aided
    ### Kiwi by 12001.1/12000 that is 1.00009167. This is a frequency increase of 0.128 Hz at 1400 Hz and 0.147 Hz at 1600 Hz.
    ### So if  SPOT_FREQ_ADJ_HZ is not blank, then modify the frequency of each spot by that floating point HZ value.  SPOT_FREQ_ADJ_HZ defaults to +.1 Hz which is the audio frequency error of a Kiwi using its internal 66.6666 Mhz oscillator 
    local freq_adj_mhz=0
    if [[ ${receiver_name} =~ KA9Q || -n "${GPS_KIWIS-}"  && ${GPS_KIWIS} =~ ${receiver_name} ]] ; then
        ### One could learn if the Kiwi is GPS controlled from the Kiwi's status page
        wd_logger 2 "No frequency adjustment for this KA9Q RX888 or GPS controlled Kiwi '${receiver_name}'"
    elif [[ -n "${SPOT_FREQ_ADJ_HZ-.1}" ]]; then
        ### The default is to add 0.1 Hz to spot frequencies, or by the value of SPOT_FREQ_ADJ_HZ specified in the wsprdaemon.conf file
        local freq_adj_hz=${SPOT_FREQ_ADJ_HZ-.1}
        freq_adj_hz=${freq_adj_hz/+/}     ## 'bc' doesn't like leading '+' signs in numbers
        freq_adj_mhz=$( echo "scale=9;(${freq_adj_hz} / 1000000)" | bc)
        wd_logger 1 "Because  [[ -n "${SPOT_FREQ_ADJ_HZ-.1}" ]] is TRUE, fixing spot frequencies of receiver '${receiver_name} by ${freq_adj_hz} Hz == ${freq_adj_mhz} MHz"
    else
         wd_logger 1 " [[ ${receiver_name} =~ KA9Q || -n "${GPS_KIWIS-}"  && ${GPS_KIWIS} =~ ${receiver_name} ]] FAILED and [[ -n "${SPOT_FREQ_ADJ_HZ-.1}" ] FAILED so no frequency adjustment for this KIWI"
    fi

    wd_logger 1 "Starting to search for wav files from '${receiver_name}' tuned to WSPRBAND '${receiver_band}'"
    local decoded_spots=0             ### Maintain a running count of the total number of spots_decoded
    local old_wsprd_decoded_spots=0   ### If we are comparing the new wsprd against the old wsprd, then this will count how many were decoded by the old wsprd

    local decoding_dir=$(get_decoding_dir_path ${receiver_name} ${receiver_band})
    cd ${decoding_dir}
    local old_kiwi_ov_count=0

    local my_daemon_pid=$(< ${DECODING_DAEMON_PID_FILE})
    local proc_file=/proc/${my_daemon_pid}/status
    local VmRSS_val=$(awk '/VmRSS/{print $2}' ${proc_file})
    local last_rss_epoch
    wd_logger 2 "At start VmRSS_val=${VmRSS_val} for my PID ${my_daemon_pid} was found in ${PWD}/${DECODING_DAEMON_PID_FILE}"
    if [[ -n "${VM_RSS_LOG_FILENAME-}" ]]; then
        wd_logger 2 "Logging VmRSS_val for my PID ${my_daemon_pid} found in ${PWD}/${DECODING_DAEMON_PID_FILE} and finding VmRSS in ${proc_file} and logging it to ${VM_RSS_LOG_FILENAME-}"
        printf "${WD_TIME_FMT}: %8d\n" -1 ${VmRSS_val} > ${VM_RSS_LOG_FILENAME}
        last_rss_epoch=${EPOCHSECONDS}
    fi

    ### Move declarations of arrays outside the loop
    local mode_wav_file_list=()
    local wav_file_list=()
    local wav_time_list=()

    rm -f "*.wav*"
    shopt -s nullglob
    wd_logger 1 "Looking for decoding client directories in ${PWD}/${DECODING_CLIENTS_SUBDIR}"
    while true; do
        if [[ ! -d ${DECODING_CLIENTS_SUBDIR} ]]; then
            wd_logger 1 "ERROR: while running in ${PWD} can't find expected dir ${DECODING_CLIENTS_SUBDIR}.  So stop trying to decode"
            break;
        fi
        local posting_clients_list=( $(find ${DECODING_CLIENTS_SUBDIR} -maxdepth 1 -type d -not -name '*mutex.lock' 2> find.stderr ) )
        if (( ${#posting_clients_list[@]} == 0 )); then
            wd_logger 1 "While running in ${PWD} can't find any posting_client subdirs in ${DECODING_CLIENTS_SUBDIR}.  So stop trying to decode"
            break;
        fi

        VmRSS_val=$(awk '/VmRSS/{print $2}' ${proc_file} )
        wd_logger 2 "My PID ${my_daemon_pid} VmRSS_val=${VmRSS_val}"
        if [[ -n "${VM_RSS_LOG_FILENAME-}" && $(( ${EPOCHSECONDS} - ${last_rss_epoch})) -ge 60  ]]; then
            printf "${WD_TIME_FMT}: %8d\n" -1 "${VmRSS_val}" >> ${VM_RSS_LOG_FILENAME}
            wd_logger 1 "Logged VmRSS_val=${VmRSS_val}"
            last_rss_epoch=${EPOCHSECONDS}
        fi

        wd_logger 1 "Asking for a list of MODE:WAVE_FILE... with: 'get_wav_file_list mode_wav_file_list ${receiver_name} ${receiver_band} ${receiver_modes}'"
        local mode_seconds_files=""           ### This string will contain 0 or more space-seperated SECONDS:FILENAME_0[,FILENAME_1...] fields 
        get_wav_file_list "mode_seconds_files"  ${receiver_name} ${receiver_band} ${receiver_modes} 
        rc=$? ; if (( rc )); then
            wd_logger 1 "Error ${rc} returned by 'get_wav_file_list mode_wav_file_list ${receiver_name} ${receiver_band} ${receiver_modes}'. 'sleep 1' and retry"
            sleep 1
            continue
        fi
        mode_wav_file_list=( ${mode_seconds_files} )        ### I tried to pass the name of this array to get_wav_file_list(), but I couldn't get 'eval...' to populate that array
        if [[ ${#mode_wav_file_list[@]} -le 0 ]]; then
            wd_logger 1 "ERROR: get_wav_file_list() returned no error, but it unexpectadly has returned no lists.  So sleep 1 and retry"
            sleep 1
            continue
        fi
        wd_logger 1 "The call 'get_wav_file_list mode_wav_file_list ${receiver_name} ${receiver_band} ${receiver_modes}' returned lists: '${mode_wav_file_list[*]}'"
        if [[ "${TEST_RECORDING_DAEMON-no}" == "yes" ]]; then
            local mode_seconds
            local seconds_files
            local index
            wd_logger 2 "get_wav_file_list() returned ${#mode_wav_file_list[@]} wspr packet files lists"
            for (( index=0; index < ${#mode_wav_file_list[@]}; ++index )); do
                local mode_seconds="${mode_wav_file_list[index]%%:*}"
                local mode_minutes=$(( mode_seconds / 60 ))
                local mode_files_string=${mode_wav_file_list[index]#*:}
                local mode_files_list=( ${mode_files_string//,/ } )
                if (( ${#mode_files_list[@]} != mode_minutes )); then
                    wd_logger 1 "ERROR:  mode_fileslist[${#mode_files_list[@]}] != mode_minutes=${mode_minutes}, so skip to next mode"
                    continue
                fi
                local file_minutes_list=()
                local one_minutes_list=()
                local minute
                local index2
                for (( index2=0; index2 < ${#mode_files_list[@]}; ++index2 )) ; do
                    local one_minute_file=${mode_files_list[index2]##*/}
                    one_minute_file=${one_minute_file%00Z_*}
                    local file_minute=${one_minute_file:11:2}
                    one_minutes_list+=( ${file_minute} )
                    file_minutes_list+=( ${one_minute_file} )
                done
                wd_logger 1 "We have been given a list of one minute files which together create a ${mode_minutes} minute wspr pkt of minutes '${one_minutes_list[*]}': ${file_minutes_list[*]}"
            done
            wd_logger 1 "Report of retuned lists is complete. Go back and call get_wav_file_list() to get new lists"
            continue
        fi
 
        ### We append the count of the A/D overload events in the last 2 minutes to the ADC_OVERLOADS_LOG_FILE_NAME file and add them to the spots reported
        local adc_overloads_count=0        ### Report by radiod and KiwiSDR of the number of OVs since radiod started, a 64 bit number
        local ka9q_rf_gain_float="20.0"   ### Report by radiod of setting it's AGC selected
        local ka9q_adc_dbfs_float="-15.0" ### Report by radiod of measurement of ADC's dbFS which should be -15.0 or lower
        local ka9q_n0_float="-999.99"     ### Report by radio of N0 in dB/Hz
        local ka9q_channel_gain_float="${KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT}"      ### Setting of radiod 's rx channel gain which can be changed by WD
        local ka9q_channel_output_float="15.0"    ### Report by radiod of the current dbFS level in PCM output stream
        ### Default "yes" as of 3.4.0: this block reads the ADC overrange (overload) count, N0, and gain from radiod's
        ### metadump status and runs the metadump gain servo.  It was gated off by default when it was added, which -
        ### combined with the pre-3.4.0 metadump SSRC bug (fixed in 18c50e9) - left the overload count stuck at 0 on
        ### the whole RX888 fleet.  Set KA9Q_METADUMP_STATUS_CHECKING_ENABLED="no" in wsprdaemon.conf to opt out (one
        ### 'metadump' subprocess per band per 2-minute cycle is the cost).
        if [[ ${receiver_name} =~ ^KA9Q && ${KA9Q_METADUMP_STATUS_CHECKING_ENABLED-yes} == "yes" ]]; then
            ### Get the rx channel status and settings from the metadump output.  The return values have to be individually parsed, so I see only complexity in creating a subroutine for this

            ka9q_get_current_status_value "adc_overloads_count" ${receiver_ip_address} ${receiver_freq_khz} "A/D overrange:"
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR:  ka9q_get_status_value() => ${rc}"
                adc_overloads_count=0   ## Make sure this is an integer
            else
                adc_overloads_count="${adc_overloads_count//[ ,]}"   ### Remove the space and commas put there by KA9Q's metsdump
                if [[ -z "${adc_overloads_count}" ]] || ! is_uint ${adc_overloads_count} ; then
                    wd_logger 1 "ERROR:  ka9q_get_status_value() returned '${adc_overloads_count}' which is not an unsigned integer"
                    adc_overloads_count=0
                else
                    wd_logger 2 "Metadump reports ${adc_overloads_count} ADC overloads occured since radiod started"
                fi
            fi

            local channel_rf_gain_value
            ka9q_get_current_status_value "channel_rf_gain_value" ${receiver_ip_address} ${receiver_freq_khz} "rf gain"   ### There is also a 'rf gain cal' value in the status file
            rc=$? ; if (( rc )); then
                channel_rf_gain_value="-99.9"
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so report error rf_gain='${channel_rf_gain_value}'"
            fi
            ka9q_rf_gain_float=${channel_rf_gain_value/dB*/}      ### remove the trailing 'dB' returned by metadump
            ka9q_rf_gain_float=${ka9q_rf_gain_float// /}     ### remove spaces
            wd_logger 2 "ka9q_get_current_status_value() => channel_rf_gain_value='${channel_rf_gain_value}' => ka9q_rf_gain_float='${ka9q_rf_gain_float}'"

            local channel_adc_dbfs_value
            ka9q_get_current_status_value "channel_adc_dbfs_value" ${receiver_ip_address} ${receiver_freq_khz} "IF pwr"
            rc=$? ; if (( rc )); then
                channel_adc_dbfs_value="-99.9"
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so report error adc_dbfs='${channel_adc_dbfs_value}'"
            fi
            ka9q_adc_dbfs_float=${channel_adc_dbfs_value/dB*/}      ### remove the trailing 'dB' returned by metadump
            ka9q_adc_dbfs_float=${ka9q_adc_dbfs_float// /}     ### remove spaces
            wd_logger 2 "ka9q_get_current_status_value() => channel_adc_dbfs_value='${channel_adc_dbfs_value}' => ka9q_adc_dbfs_float='${ka9q_adc_dbfs_float}'"

            local channel_n0_value
            ka9q_get_current_status_value "channel_n0_value" ${receiver_ip_address} ${receiver_freq_khz} "N0"
            rc=$? ; if (( rc )); then
                channel_n0_value="-999.9"
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so report error N0='${channel_n0_value}'"
            fi
            ka9q_n0_float=${channel_n0_value/dB*/}   ### remove the trailing 'dB/Hz' returned by metadump
            ka9q_n0_float=${ka9q_n0_float// /}     ### remove spaces
            wd_logger 2 "ka9q_get_current_status_value() => channel_n0_value='${channel_n0_value}' => ka9q_n0_float='${ka9q_n0_float}'"

            local channel_gain_value
            ka9q_get_current_status_value "channel_gain_value" ${receiver_ip_address} ${receiver_freq_khz} "gain"
            rc=$? ; if (( rc )); then
                channel_gain_value="60" ### The default in the radiod.conf file
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so report default gain='${channel_gain_value}'"
            fi
            ka9q_channel_gain_float=${channel_gain_value% dB}       ### remove the trailing ' dB' returned by metadump
            ka9q_channel_gain_float=${ka9q_channel_gain_float##* }   ### remove everything through the last space, which should leave the float
            wd_logger 1 "ka9q_get_current_status_value() => channel_gain_value='${channel_gain_value}' which we parse into ka9q_channel_gain_float='${ka9q_channel_gain_float}'"

            local channel_output_level_value    ### Report of The output level to the pcm stream and thus ot the wav files.
            ka9q_get_current_status_value "channel_output_level_value" ${receiver_ip_address} ${receiver_freq_khz} "output level"
            rc=$? ; if (( rc )); then
                channel_output_level_value="60 dB" ### The default in the radiod.conf file
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so report default gain='${channel_output_level_value}'"
            fi
            ka9q_channel_output_float=${channel_output_level_value/dB*/}   ### removed the ' db" returned by metadump
            ka9q_channel_output_float=${ka9q_channel_output_float// /}    ### remove the spaces
            wd_logger 2 "ka9q_get_current_status_value() => channel_output_level_value='${channel_output_level_value}' => ka9q_channel_output_float='${ka9q_channel_output_float}'"

            local first_mode_files=${mode_wav_file_list[0]}     ### each entry has the form:  <MODE_SECONDS>:<WAV_FILE_0>,<WAV_FILE_1>[,<WAV_FILE_.>]
                  first_mode_files=${first_mode_files#*:}        ### Chop off the  <MODE_SECONDS>:
            local first_mode_wav_files_list=( ${first_mode_files//,/ } )
            local newest_one_minute_wav_file=${first_mode_wav_files_list[-1]}

            local sox_peak_dBFS_value=0
            local sox_channel_level_adjust=0
            ### sox_channel_level_adjust is read in exactly one place, below: the branch which needs it is
            ### reached only for an INTEGER wav file, on a band which is not WWV/CHU, with
            ### KA9Q_PEAK_LEVEL_SOURCE="WAV".  Everywhere else the value is computed and then thrown away.
            ### Working it out costs a full 'sox -n stats' decode of the file, which on a GRAPE/PSWS site's
            ### 60 second IQ recordings is ~11 CPU seconds per channel per minute (KI4AFE, 2026-09-14: seven
            ### WWV channels doing this kept six cores busy and pushed the FT8/FT4 decoders a cycle behind).
            ### radiod's own 32 bit float output is the modern default, so on most sites today this was pure
            ### waste.  Decide whether the answer can be used BEFORE paying for it.  The 'soxi' here reads
            ### only the header and is the same test the branch below makes.
            local wav_file_is_float=$(soxi ${newest_one_minute_wav_file} 2>/dev/null | grep "Sample Encoding: 32-bit Floating Point PCM" )
            local sox_peak_level_is_used="yes"
            if [[ -n "${wav_file_is_float}" ]]; then
                sox_peak_level_is_used="no"        ### float files leave the channel gain at 0 dB
            elif [[ ${receiver_band} =~ ^WWV|^CHU ]]; then
                sox_peak_level_is_used="no"        ### gain changes are disabled on WWV/CHU channels
            elif [[ ${KA9Q_PEAK_LEVEL_SOURCE} != "WAV" ]]; then
                sox_peak_level_is_used="no"        ### this site steers the gain from 'metadump', not from the wav
            fi
            if [[ ! -f ${newest_one_minute_wav_file} ]]; then
                wd_logger 1 "ERROR: The newest file '${newest_one_minute_wav_file}' in the list of files in '${mode_wav_file_list[*]}' doesn't exist"
            elif [[ "${sox_peak_level_is_used}" == "no" ]]; then
                wd_logger 2 "The peak level of '${newest_one_minute_wav_file##*/}' cannot change this channel's gain, so not running 'sox -n stats' over it"
            else
                sox ${newest_one_minute_wav_file} -n stats >& sox-stats.log
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: 'sox ${newest_one_minute_wav_file}' => ${rc}:\n$(<sox-stats.log)"
                else
                    local sox_stats_list=( $(  awk '/Pk lev dB/{printf "%s ", $4};  /RMS Pk dB/{printf "%s ", $4};  /RMS Tr dB/{printf "%s\n", $4}' sox-stats.log ) )
                    if (( ${#sox_stats_list[@]} != 3 )); then
                        wd_logger 1 "ERROR: awk didn't extract the expected three dB values from sox-stats.log:\n$(<sox-stats.log)"
                    else
                        sox_peak_dBFS_value=${sox_stats_list[0]}
                        sox_channel_level_adjust=$(echo "scale=0; (${SOX_OUTPUT_DBFS_TARGET} - ${sox_peak_dBFS_value})/1" | bc )
                    fi
                fi
            fi
            if (( sox_channel_level_adjust != 0 )); then
                wd_logger 1 "sox reports the peak dBFS value of the most recent 2 minute wave file '${newest_one_minute_wav_file##*/}' is ${sox_peak_dBFS_value}, so sox suggests a ${sox_channel_level_adjust} dB adjustment in channel gain"
            fi
 
            local ka9q_status_ip=""
            ka9q_get_current_status_value "ka9q_status_ip" ${receiver_ip_address} ${receiver_freq_khz} "status dest"
            rc=$?
            ka9q_status_ip="${ka9q_status_ip// /}"     ### Removes any leading or trailing spaces present in the status message
            if (( rc )); then
                wd_logger 1 "ERROR:  ka9q_get_current_status_value() => ${rc}, so can't find ka9q_status_ip => can't change output gain with 'tune'"
            elif ! wd_ip_is_valid "${ka9q_status_ip}" && ! [[ "${ka9q_status_ip}" =~ \.local:[0-9] ]]; then
                wd_logger 1 "ERROR: got invalid IP address ka9q_get_current_status_value() => ka9q_status_ip='${ka9q_status_ip}', so can't change output gain with 'tune'"
            else
                wd_logger 2 "ka9q_get_current_status_value() => ka9q_status_ip=${ka9q_status_ip}, so we have the IP address for executing a channel gain adjustment with 'tune' if it is needed"
                local ka9q_channel_level_adjust=$( echo "scale=0; (${KA9Q_OUTPUT_DBFS_TARGET} - ${ka9q_channel_output_float})/1" | bc )
                ### wav_file_is_float was read above, where it decides whether the peak level is worth measuring
                local channel_level_adjust
                if (( last_adc_overloads_count == -1 )); then
                    ### We are processing the first WSPR packet
                    if [[ -n "${wav_file_is_float}" ]]; then
                        channel_level_adjust=$(( - $(printf "%.0f" ${ka9q_channel_gain_float}) ))
                        wd_logger 1 "This is the first decode of 32 bit float wav files, so change the channel gain by ${channel_level_adjust} dB from its radiod setting of ${channel_gain_value} dB so gain is 0  dB"
                    else
                        wd_logger 1 "Applying the full ka9q_channel_level_adjust channel gain adjustment channel_level_adjust=${ka9q_channel_level_adjust} at startup of WD"
                        channel_level_adjust=${ka9q_channel_level_adjust}
                    fi
                else
                    ### We are processing the second or subsequent WSPR packet
                    if [[ -n "${wav_file_is_float}" ]]; then
                        wd_logger 1 "This is is the second or later float file decode leave the gain at 0"
                        channel_level_adjust=0     ### Signal that channel gain should be left at the '0' gain programed in the first cycle
                    elif [[ ${receiver_band} =~ ^WWV|^CHU ]]; then
                         wd_logger 1 "This is is the second or later int file and gain changes on this WWV/CHU channel '${receiver_band}' are disabled"
                          channel_level_adjust=0
                    else
                        wd_logger 2 "For this second or later int file decode radiod says adjust channel gain by ${ka9q_channel_level_adjust} dB, while sox says adjust by ${sox_channel_level_adjust} dB"
                        if [[ ${KA9Q_PEAK_LEVEL_SOURCE} == "WAV" ]]; then
                            channel_level_adjust=${sox_channel_level_adjust}
                            wd_logger 1 "Using peak RMS level reported by sox to specify the desired channel gain change to be ${channel_level_adjust}"
                        else
                            channel_level_adjust=${ka9q_channel_level_adjust}
                            wd_logger 1 "Using peak RMS level reported by 'metadump' to specify the desired channel gain change to be ${channel_level_adjust}"
                        fi
                        local limited_adjust_value=${channel_level_adjust}
                        if (( limited_adjust_value != 0 )); then
                            if (( limited_adjust_value < ${KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MIN--10} )); then limited_adjust_value=${KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MIN--10}; fi
                            if (( limited_adjust_value > ${KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MAX-10}  )); then limited_adjust_value=${KA9Q_CHANNEL_GAIN_ADJUST_DOWN_MAX-10};  fi
                        fi
                        if (( limited_adjust_value != channel_level_adjust )); then
                            wd_logger 1 "Limiting the channel_adjust value by changing it from ${channel_level_adjust} to ${limited_adjust_value}"
                            channel_level_adjust=${limited_adjust_value}
                        fi
                    fi
                fi
                if (( channel_level_adjust != 0 )); then
                    local ka9q_channel_gain_int=$(printf "%.0f" ${ka9q_channel_gain_float})
                    local new_channel_gain_dB=$(( ka9q_channel_gain_int + channel_level_adjust ))
                    wd_logger 1 "Changing channel gain by ${channel_gain_value} dB from ${channel_gain_value} to ${new_channel_gain_dB}"
                    ### Resolve the channel's real radiod SSRC (not the frequency) - the same handle metadump uses,
                    ### so the gain command addresses the right channel on both old and new radiod SSRC conventions.
                    local tune_ssrc
                    ka9q_resolve_ssrc tune_ssrc "${receiver_ip_address}" "${receiver_freq_khz}"
                    timeout 5 tune --radio ${ka9q_status_ip} --ssrc ${tune_ssrc} --gain ${new_channel_gain_dB}
                    rc=$? ; if (( rc )); then
                        wd_logger 1 "ERROR: 'timeout 5 tune --radio  ${ka9q_status_ip} --ssrc ${tune_ssrc} --gain ${new_channel_gain_dB}' => ${rc}"
                    fi
                fi
            fi
            ### End of section which monitors and controls a KA9Q-radio SDR
        elif [[ -f  kiwi_recorder.log ]]; then
            ### Monitor a KiwiSDR
            wd_logger 1 "Getting the new overload count value from the Kiwi '${receiver_name}'"
            get_kiwirecorder_ov_count  adc_overloads_count ${receiver_name}           ### here I'm reusing current_kiwi_ov_count since it also equals the number of OV events since the kiwi started
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'get_kiwirecorder_ov_count  adc_overloads_count ${receiver_name}'  => ${rc}"
            else
                wd_logger 1 "'get_kiwirecorder_ov_count  adc_overloads_count ${receiver_name}'  => ${rc}"
            fi
        else
            wd_logger 1 "Not a KA9Q or KiwiSDR, so there is no overload information"
        fi

        ### Calculate overloads which occured during this WSPR cycle
        local new_sdr_overloads_count=0
        if [[ -z "${last_adc_overloads_count}" ]] ; then
            wd_logger 1 "ERROR: last_adc_overloads_count is empty"
            new_sdr_overloads_count=0
        elif (( last_adc_overloads_count == -1 )); then
            wd_logger 1 "This is the first overloads count after startup, so just set last_adc_overloads_count equal to adc_overloads_count=${adc_overloads_count}"
            new_sdr_overloads_count=0
        else
            declare  MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT=${MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT-2147483646}          ### The Timescale field can't store integers larger than this

            if ! is_uint "${adc_overloads_count}" || ! is_uint "${last_adc_overloads_count}" ; then 
                wd_logger 1 "ERROR: invalid adc_overloads_count='${adc_overloads_count}' or last_adc_overloads_count='${last_adc_overloads_count}'"
                sleep 60
                echo ${force_abort}
            fi
            new_sdr_overloads_count=$(( adc_overloads_count - last_adc_overloads_count ))
            wd_logger 2 "adc_overloads_count '${adc_overloads_count}' - last_adc_overloads_count '${last_adc_overloads_count}' =>  new_sdr_overloads_count '${new_sdr_overloads_count}'"
            if [[ ${new_sdr_overloads_count} -lt 0 ]]; then
                wd_logger 1 "new_sdr_overloads_count '${new_sdr_overloads_count}' is less than 0, so count has rolled over and just use {adc_overloads_count '${adc_overloads_count}'"
                new_sdr_overloads_count=${adc_overloads_count}
            elif [[  ${new_sdr_overloads_count} -gt ${MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT}  ]]; then
                wd_logger 1 "WARNING: new_sdr_overloads_count=${new_sdr_overloads_count} is greater than MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT=${MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT}, so report that max value"
                new_sdr_overloads_count=${MAX_ACCEPTABLE_ADC_OVERLOADS_COUNT}
            fi
        fi

        ### Extract the time of the first wav file in the first list of wav files (e.e the 2 minute list) and use that time for the wav file time in the first field of the ad-overloads.log file line
        local ov_returned_files=${mode_wav_file_list[0]}
        local ov_comma_separated_files=${ov_returned_files#*:}        ### Chop off the SECONDS: leading the list
        local ov_wav_file_list=( ${ov_comma_separated_files//,/ } )
        local ov_wav_file=$(basename ${ov_wav_file_list[0]})
        local ov_first_input_wav_filename="${ov_wav_file:2:6}_${ov_wav_file:9:4}.wav"

        if (( ${adc_overloads_print_line_count} % ${ADC_LOG_HEADER_RATE-16} == 0)) ; then
             printf "DATE_TIME          OV_COUNT  NEW_OVs  RF_GAIN     ADC_DBFS        N0   CH_DBFS   CH_GAIN\n"  >> ${ADC_OVERLOADS_LOG_FILE_NAME}
        fi
        (( ++adc_overloads_print_line_count ))
        printf "%s: %10d  %7d    %5.1f        %5.1f    %6.1f     %5.1f     %5.1f\n"  ${ov_first_input_wav_filename} ${adc_overloads_count} ${new_sdr_overloads_count} ${ka9q_rf_gain_float} ${ka9q_adc_dbfs_float} ${ka9q_n0_float} ${ka9q_channel_output_float} ${ka9q_channel_gain_float} >> ${ADC_OVERLOADS_LOG_FILE_NAME}
        truncate_file ${ADC_OVERLOADS_LOG_FILE_NAME} 1000000       ## limit the size of the file

        wd_logger 1 "The SDR reported ${new_sdr_overloads_count} new overload events in this 2 minute cycle"

        last_adc_overloads_count=${adc_overloads_count}

        ### Decode each of the one or more lists of MODE:file2...., e.g. W2:file1.wav,file2.wav then F5:file1.wav,file2.wav,file3.wav,...
        local returned_files
        for returned_files in ${mode_wav_file_list[@]}; do
            local returned_seconds=${returned_files%:*}
            local returned_minutes=$(( returned_seconds / 60 ))
            local comma_separated_files=${returned_files#*:}
            local wav_files=${comma_separated_files//,/ }
            local wav_files_list=( ${wav_files} )

            wd_logger 1 "For second ${returned_seconds} seconds == ${returned_minutes} minutes got list of ${#wav_files_list[*]} files '${wav_files_list[*]##*/}'"

            ### This is a block of diagnostic code 
            local  wav_time_list=()                         ### I couldn't get this to work:  $( IFS=$'\n'; cut -c 12-13 <<< "${wav_files_list[@]}") )
            if [[ "${CHECK_WAV_FILES-yes}" == "yes" ]]; then
                local found_all_files="yes"
                local index
                for (( index=0; index < ${#wav_files_list[@]}; ++index )); do
                    local file_to_test=${wav_files_list[${index}]}
                    local file_name=${file_to_test##*/}
                    wav_time_list+=( ${file_name:11:2} )
                    if ! [[ -f ${file_to_test} ]]; then
                        wd_logger 1 "ERROR: minute ${wav_time_list[${index}]} file ${file_to_test} from wav_files_list[${index}] does not exist"
                        found_all_files="no"
                    fi
                done
                if [[ ${found_all_files} == "no" ]]; then
                    wd_logger 1 "ERROR: one or more wav files returned by get_wav_file_list are missing, so skip processing minute ${returned_minutes} wav files"
                    continue
                fi
            fi

            local wd_string="${wav_time_list[*]}"
            wd_logger 1 "For WSPR packets of length ${returned_seconds} seconds for minutes ${wd_string}, got list of files ${wav_files_list[*]##*/}"
            ### End of diagnostic code

            if [[ ${receiver_modes_list[0]} =~ ^[IJK] ]]; then
                wd_logger 1 "We are configured to only record and archive IQ files"
                ### Queue the wav file to a directory in the /dev/shrm/wsprdaemon file system.  The watchdog daemon calls a function every odd minute which
                ### Compresses those wav files into files which are saved in non-volatile storage under ~/wsprdaemon
                if (( ${#wav_files_list[@]} != 1 )); then
                    wd_logger 1 "ERROR: IQ mode records one one1 minute file at a time, but we have been given a list of ${#wav_files_list[@]} wav files. So we will be processing only the first of these:\n${wav_files_list[*]}"
                else
                    wd_logger 1 "Compresing and archiving ${wav_files_list[0]}"
                fi

                local iq_file_name
                if [[  ${wav_files_list[0]} =~ _usb.wav ]]; then
                    ### wd-record names all wav files as '_usr.wav' (Upper Sideband), but in this mode the wav file contains IQ sameples
                    iq_file_name=${wav_files_list[0]/_usb.wav/_iq.wav}
                    mv ${wav_files_list[0]} ${iq_file_name}
                else
                    iq_file_name="${wav_files_list[0]}"
                fi
                ### This ran TWO full 'sox' decodes of every IQ file, once a minute for every WWV/CHU channel.
                ### On a GRAPE/PSWS site that was the single largest consumer of the machine: at KI4AFE on
                ### 2026-09-14, seven WWV channels here and in the gain-adjust code above held the load average
                ### at 80-85 on a 16 thread Ryzen and pushed the FT8/FT4 decoders a cycle behind, which is what
                ### 'wdb' was reporting as BEHIND.  Of the six numbers they produced, only 'Samples read' was
                ### ever acted on -- the completeness test below -- and the file's header and size give that
                ### exact integer for free.  The three dB values only ever reached the log line below, so they
                ### are now measured solely when someone has actually turned the verbosity up to ask for them.
                local wav_file_samples
                wav_file_samples=$( wav_file_sample_count ${iq_file_name} )
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: can't count the samples in IQ file '${iq_file_name}'"
                    wav_file_samples=0
                fi
                if (( verbosity >= 2 )); then
                    local wav_file_stats_list=( $(sox ${iq_file_name} -n stats |&  awk '/Pk lev dB/{printf "%s ", $4};  /RMS Pk dB/{printf "%s ", $4};  /RMS Tr dB/{printf "%s\n", $4}' ) )
                    wd_logger 2 "IQ file INFO: '${iq_file_name}' contains ${wav_file_samples} samples. dbFS peak value = ${wav_file_stats_list[0]-?}, RMS_dBFS = ${wav_file_stats_list[1]-?}, RMS Trough dB = ${wav_file_stats_list[2]-?}"
                else
                    wd_logger 1 "IQ file INFO: '${iq_file_name}' contains ${wav_file_samples} samples"
                fi

                local expected_samples
                case ${receiver_modes_list[0]} in
                    I1)
                        expected_samples=${WWV_IQ_SAMPLES_PER_MINUTE-1920000}          ### mode I1 is 16000 sps which is used to record WWV and CHU
                        ;;
                    J1)
                        expected_samples=5760000                                       ### mode J1 is 100000 sps which is used to record SUPERDARN signals
                        ;;
                    K1)
                        expected_samples=960000                                       ### mode K1 is 12000 sps which is used to record N6NC signals
                        ;;
                    *)
                        wd_logger 1 "ERROR: invalid mode ${receiver_modes_list[0]} was specified"
                        wd_rm ${iq_file_name}
                        continue
                        ;;
                esac

                if (( wav_file_samples != expected_samples )); then
                    wd_logger 1 "ERROR: IQ file ' ${iq_file_name}' has ${wav_file_samples} samples, not the expected ${expected_samples} samples, so flush it;\n$(sox  ${iq_file_name} -n stat 2>&1 )"
                    wd_rm ${iq_file_name}
                else
                    wd_logger 1 "IQ file ${iq_file_name} has ${wav_file_samples} samples"
                    archive_wav_file ${iq_file_name} ${receiver_name} ${receiver_band}
                    rc=$? ; if (( rc )); then
                        wd_logger 1 "ERROR: 'archive_wav_file ${iq_file_name} ${receiver_name} ${receiver_band}' => ${rc}"
                    else
                        wd_logger 1 "Archived wav file ${iq_file_name}  ${receiver_name} ${receiver_band}"
                    fi
                fi
                ### Go back and check for other modes
                continue
            fi

            local wav_file_freq_hz=${wav_files_list[0]##*Z_}   ### Remove the year/date/time
            wav_file_freq_hz=${wav_file_freq_hz%_*}         ### Remove the _usb.wav

            local sox_rms_noise_level_float="-999.9"
            local fft_noise_level_float="-999.9"
            local rms_line=""
            local processed_wav_files="no"
            local sox_signals_rms_fft_and_overload_info=""  ### This string will be added on to the end of each spot and will contain:  "rms_noise fft_noise ov_count"
            ### The 'wsprd' and 'jt9' commands require a single wav file, so use 'sox to create one from the list of one minute wav files
            local first_wav_file_name=${wav_files_list[0]##*/}
            local decoder_input_wav_filename="${first_wav_file_name:2:6}_${first_wav_file_name:9:4}.wav"
            local decoder_input_wav_filepath=$(realpath ${decoder_input_wav_filename})

            local sox_effects="${SOX_ASSEMBLE_WAV_FILE_EFFECTS-}"

            wd_logger 1 "sox is creating a 2/5/15/30 minute long wav file ${decoder_input_wav_filepath} using '${sox_effects}' effects"

            ### Concatenate the one minute files to create a single 2/5/15/30 minute file
            ### Since WD 3.3.x pcmrecord may be reording 1 minute 32 bit float files, 
            ### so add '-b 16 -e signed-integer' to instruct sox to alway output a 16 bit PCM file which is the format accepted by wsprd and jt9
            ### from: chatgbt:  sox --combine concatenate file1.wav file2.wav -b 16 -e signed-integer output.wav

            ### Get stats on the input files
            local rc
            sox --combine concatenate ${wav_files_list[@]} -n stat >& ${SOX_LOG_FILE}
            rc=$? ; if (( rc )); then
                 wd_logger 1 "ERROR: while getting stats for the one minute files with 'sox --combine concatenate ${wav_files_list[@]} -n stat >& ${SOX_LOG_FILE}' => ${rc}:\n$(< ${SOX_LOG_FILE})"
             fi
            local max_input_float_amplitude=$(awk  '/Maximum amplitude:/{print $3}' ${SOX_LOG_FILE})
            local gain_in_db    ### In case we can't get the gain from sox
            local sox_normalization_dBFS=${SOX_NORMALIZATION_DBFS--1}        ### Default -1 dBFS creates 16 bit int wav file with max value 0.891251
            local sox_normalization_linear=$(bc -l <<< "scale = 6; e(${sox_normalization_dBFS}/20 * l(10))")
            if ! is_a_float "${max_input_float_amplitude}" ; then
                gain=0
                wd_logger 1 "ERROR: can't get 'Maximum amplitude' of the input wav files from ${SOX_LOG_FILE}:\n$(<${SOX_LOG_FILE})"
            elif [[ "${max_input_float_amplitude}" =~ ^-?0+(\.0+)?$ ]]; then
                gain=0
                wd_logger 1 "ERROR: ${max_input_float_amplitude} is an int or float zero in ${SOX_LOG_FILE}:\n$(<${SOX_LOG_FILE})"
            else
                ### We are certain that ${max_input_float_amplitude} is not a zero
                local gain_in_db=$(bc -l <<< "scale = 1; 20 * l( ${sox_normalization_linear} / ${max_input_float_amplitude} ) / l(10)")
                wd_logger 1 "The 'Maximum amplitude' of the input files is ${max_input_float_amplitude}, so sox will automatically apply ${gain_in_db} dB gain while creating the 16bit PCM wav file"
            fi
            wd_logger 2 "Finished getting AGC stats"

            ### Create a 16 bit int wav file from a list of input int or float wav files and normalize the output to -1 dBFS
            ### Replace the '-' with '_' in the print string or wd_logger's echo command gets confused by them
            wd_logger 1 "Creating a single 2 minute wav file with: 'sox __combine concatenate ${wav_files_list[*]} _b 16 _e signed_integer ${decoder_input_wav_filepath} __norm=${sox_normalization_dBFS}  ${sox_effects}'"

            ### Each input is labelled 12000 sps, which changes only the header, never a sample.  kiwirecorder writes 11999 into its
            ### header, and ubersdr's jt9 refuses any rate but 11025 or 12000 ("unsupported WAV sample rate"), as WSJT-X's
            ### readwav.f90 does, so every Kiwi FST4W decode failed (42 of 42 at ON5KQ-BL on 2026-10-17).  The old jt9 and both
            ### wsprds never read the rate and decoded these files as 12000 sps anyway.
            local sox_input_args=()
            local wav_file
            for wav_file in ${wav_files_list[@]}; do
                sox_input_args+=( -r 12000 ${wav_file} )
            done
            sox --combine concatenate ${sox_input_args[@]} -b 16 -e signed-integer ${decoder_input_wav_filepath} --norm=${sox_normalization_dBFS}  ${sox_effects} >& ${SOX_LOG_FILE}
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: 'sox ${wav_files_list[*]} ${decoder_input_wav_filepath}  ${sox_effects} -n stat' => ${rc}:\n$(<  ${SOX_LOG_FILE})"
                if [[ -f ${decoder_input_wav_filepath} ]]; then
                    local rc1
                    wd_rm ${decoder_input_wav_filepath}
                    rc1=$? ; if (( rc1 )); then
                        wd_logger 1 "ERROR: after sox returned error ${rc}, then 'wd_rm ${decoder_input_wav_filepath} returned error ${rc1}"
                    fi
                fi
                sleep 1
                continue
            fi
            wd_logger 1 "sox created ${decoder_input_wav_filepath} from ${#wav_files_list[@]} one minute wav files"

            ### Get statistics about the newly created wav file.  (A 'wd_logger 2 "$(sox ... -n stats)"' here used to run a whole
            ### extra sox pass every cycle, whatever the log level, to log what this computes.)
            wav_stats ${decoder_input_wav_filepath} >& ${SOX_LOG_FILE}
            wd_logger 2 "     $(< ${SOX_LOG_FILE})"
            local sox_peak_level_db_float=$(awk '/^Pk lev/{print $NF}' ${SOX_LOG_FILE})
            rc=$( echo "${sox_peak_level_db_float} > ${SOX_MAX_PEAK_LEVEL}" | bc )
            if (( rc == 1 )); then
                wd_logger 1 "ERROR: sox reports a wav file overrange: $( awk '/^Pk lev/ || /RMS/ { printf "%s, ", $0 }' ${SOX_LOG_FILE})"
            else
                wd_logger 1 "sox created a wav file with these characteristics:  $( awk '/^Pk lev/ || /RMS/ { printf "%s, ", $0 }' ${SOX_LOG_FILE})"
            fi

            ## Get statistics about the max level info directly from the input wav files
            local python_peak_level_linear_float=0
            local python_peak_level_dBFS_float=0
            ### wd-noise-tools prints exactly what get-peak-wav-sample.py prints, without starting python3 and numpy (see wd-setup.sh)
            local peak_cmd=( python3 ${GET_PEAK_WAV_SAMPLE_CMD} )
            if [[ ${WD_NOISE_TOOLS-c} == "c" && -x ${WD_NOISE_TOOLS_CMD-} ]]; then
                peak_cmd=( ${WD_NOISE_TOOLS_CMD} peak )
            fi
            "${peak_cmd[@]}" ${wav_files_list[@]} >& ${GET_PEAK_WAV_SAMPLE_LOG_FILE}    ### Dump all output to a log file so it can be printed out if there is an error
            rc=$? ; if (( rc )); then
                wd_logger 1 "ERROR: '${peak_cmd[*]##*/} ${wav_files_list[*]##*/}' => ${rc}:\n$(<${GET_PEAK_WAV_SAMPLE_LOG_FILE})"
            else
                { read python_peak_level_linear_float; read python_peak_level_dBFS_float; } < ${GET_PEAK_WAV_SAMPLE_LOG_FILE}    ### Very efficient way to extract those two lines into variables
                wd_logger 1 "'${peak_cmd[*]##*/} ${wav_files_list[*]##*/}' reported python_peak_level_linear_float=${python_peak_level_linear_float}, python_peak_level_dBFS_float=${python_peak_level_dBFS_float}"
            fi

            ### To mimnimize the amount of Linux process schedule thrashing, limit the number of active decoding jobs to the number of physical CPUs
            local got_cpu_semaphore=""
            if [[ ${DECODING_FREE_CPUS-0} -eq 0 ]]; then
                wd_logger 2 "We are not configured to limit the number of active decoding CPUs"
            else
                wd_logger 1 "We are configured to limit the number of active decoding CPUs to ${DECODING_FREE_CPUS}"
                local max_running_decodes
                max_running_decodes=$(( $(nproc) - ${DECODING_FREE_CPUS} ))
                if [[ ${max_running_decodes} -lt 1 ]] ; then
                    wd_logger 1 "ERROR: configured value DECODING_FREE_CPUS=${DECODING_FREE_CPUS} would leave none of the $(nproc) cpus free to run WSPR decodes.  So setting max_running_decodes to 1 cpu"
                    max_running_decodes=1
                else
                    wd_logger 1 "The configured value DECODING_FREE_CPUS=${DECODING_FREE_CPUS} on this CPU with $(nproc) cores has resulted in max_running_decodes=${max_running_decodes}"
                fi
                local max_job_wait_secs=${DECODE_CPU_MAX_WAIT_SECS-60}   ### Proceed with decoding after 60 seconds whether or not there is a free CPU
                claim_cpu ${max_running_decodes} ${max_job_wait_secs}
                rc=$? ; if (( rc )); then
                    got_cpu_semaphore="no"
                    wd_logger 1 "ERROR: 'claim_cpu ${max_running_decodes} ${max_job_wait_secs}' => ${rc}, but start decoding anyway"
                else
                    got_cpu_semaphore="yes"
                    wd_logger 1 "Got semaphore and so can start decoding"
                fi
            fi

            > decodes_cache.txt                             ### Create or truncate to zero length a file which stores the decodes from all modes
            if [[ ${#receiver_modes_list[@]} -eq 1 && ${receiver_modes_list[0]} == "W0" || " ${receiver_modes_list[*]} " =~ " W${returned_minutes} " ]]; then
                wd_logger 1 "Starting WSPR decode of ${returned_seconds} second wav file"

                local decode_dir="W_${returned_seconds}"
                mkdir -p ${decode_dir}

                ###  For mode "W0":  wsprd -o 0 -q -s -H <everything else>
                ### -o - use a ZERO as the number
                ### -q - "quick" decoding
                ### -s - single-pass
                ### - H - Do not use the hash table
                declare DEFAULT_WO_WSPSRD_CMD_FLAGS="-o 0 -q -s -H"

                local wsprd_flags="${WSPRD_CMD_FLAGS}"
                local wsprd_spreading_flags="${wsprd_flags}"
                if [[ ${#receiver_modes_list[@]} -eq 1 && ${receiver_modes_list[0]} == "W0" ]]; then
                    wsprd_flags="${WO_WSPSRD_CMD_FLAGS-${DEFAULT_WO_WSPSRD_CMD_FLAGS}}"
                    wsprd_spreading_flags="${wsprd_flags}"
                    wd_logger 1 "Decoding mode W0, so run 'wsprd ${wsprd_flags}"
                fi

                cd ${decode_dir}

                ### wsprd get the spotline date/time from the filename, so we can't pass the full filepath to wsprd
                ln ${decoder_input_wav_filepath} ${decoder_input_wav_filename} 

                wd_decoders_refresh             ### Switch to the ubersdr decoders once their background build has installed them
                local start_time=${SECONDS}
                local decode_start_epoch=${EPOCHSECONDS}
                decode_wspr_wav_file ${decoder_input_wav_filename}  ${wav_file_freq_hz} ${rx_khz_offset} wsprd_stdout.txt "${wsprd_flags}" "${wsprd_spreading_flags}"
                rc=$?

                rm  ${decoder_input_wav_filename}
                cd - >& /dev/null
                ### Back to recording directory

                ### File the outcome with the decode-health ledger.  rc=124 means the 'timeout' killed
                ### wsprd, so this cycle reported no spots; a merely slow decode is not a fault by itself
                ### -- wd-decode-health.sh only reports a band which stays behind cycle after cycle.
                wd_decode_health_record "${receiver_name}" "${receiver_band}" "W_${returned_seconds}" \
                    "$( wd_decode_health_epoch_from_filename ${wav_files_list[0]} )" "${returned_seconds}" \
                    "${decode_start_epoch}" "$(( SECONDS - start_time ))" "${rc}"

                if (( rc )); then
                    wd_logger 1 "ERROR: After $(( SECONDS - start_time )) seconds. For mode W_${returned_seconds}: 'decode_wspr_wav_file ${decoder_input_wav_filename}  ${wav_file_freq_hz} ${rx_khz_offset} wsprd_stdout.txt' => ${rc}"
                else
                    if [[ ! -s ${decode_dir}/ALL_WSPR.TXT.new ]]; then
                        wd_logger 1 "wsprd found no spots"
                    else
                        wd_logger 1 "wsprd decoded $(wc -l < ${decode_dir}/ALL_WSPR.TXT.new) spots"
                        wd_logger 2 "wsprd decoded $(wc -l < ${decode_dir}/ALL_WSPR.TXT.new) spots:\n$(< ${decode_dir}/ALL_WSPR.TXT.new)"
                        awk -v pkt_mode=${returned_minutes} '{printf "%s %s\n", $0, pkt_mode}' ${decode_dir}/ALL_WSPR.TXT.new  >> decodes_cache.txt                       ### Add the wspr pkt mode (== 2 or 15 minutes) to each ALL_WSPR.TXT spot line
                    fi

                    local sdr_noise_level_adjust_float=0       ## This must be zero or a positive value
                    if [[ -n "${python_peak_level_dBFS_float}" ]]; then
                        ### When the one minute wav files are floats, then radiod was set to 0 dB gain and sox was configured to normalize the levels by (python_peak_level_dBFS_float - 1) 
                        ### So adjust the levels by how much the normalization gain differs from the +60 dB gain assumed by the calculate_nl_adjustments()
                        sdr_noise_level_adjust_float=$( echo "scale=2; ( -(${python_peak_level_dBFS_float})  - 60  - 1)/1.0" | bc )
                        wd_logger 2 "Adjust the FFT/C2 and RMS data by ${sdr_noise_level_adjust_float} dB to compensate for the normalization by sox of the decoded wav file"
                    elif [[ "${ka9q_channel_gain_float}" != "${KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT}" ]]; then
                        ### the one minute wav files are ints
                        sdr_noise_level_adjust_float=$( echo "scale=2; (${ka9q_channel_gain_float} - ${KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT})/1.0" | bc )
                        wd_logger 1 "Adjust the FFT/C2 and RMS data by (ka9q_channel_gain_float=${ka9q_channel_gain_float} - KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT-${KA9Q_DEFAULT_CHANNEL_GAIN_DEFAULT}) = ${sdr_noise_level_adjust_float}"
                    fi

                    ### Output a noise line  which contains 'DATE TIME + three sets of four space-separated statistics'i followed by the two FFT values followed by the approximate number of overload events recorded by a Kiwi during this WSPR cycle:
                    ###                           Pre Tx                                                        Tx                                                   Post TX
                    ###     'Pk lev dB'  'RMS lev dB'  'RMS Pk dB'  'RMS Tr dB'        'Pk lev dB'  'RMS lev dB'  'RMS Pk dB'  'RMS Tr dB'       'Pk lev dB'  'RMS lev dB'  'RMS Pk dB'  'RMS Tr dB      RMS_noise C2_noise  New_overload_events'
                    local c2_filename="${decode_dir}/000000_0001.c2" ### -c instructs wsprd to create the C2 format file "000000_0001.c2"
                    if [[ ! -f ${C2_FFT_CMD} ]]; then
                        wd_logger 1 "ERROR: Can't find the '${C2_FFT_CMD}' script"
                        if [[ ${got_cpu_semaphore} == "yes" ]]; then
                            free_cpu
                            rc=$? ; if (( rc )); then
                            wd_logger 1 "ERROR: 'free_cpu' => ${rc}, but ignoring since we are aborting decoding because '${C2_FFT_CMD}' doesn't exist"
                        else
                            wd_logger 1 "Put cpu_busy semaphore now that decoding is done"
                            fi
                        fi
                        sleep 1
                        return 1
                    fi
                    local c2_fft_noise_level_float
                    ### wd-noise-tools c2noise prints what c2_noise.py prints, in ~1/30 the CPU (see wd-noise-tools.c and wd-setup.sh)
                    if [[ ${WD_NOISE_TOOLS-c} == "c" && -x ${WD_NOISE_TOOLS_CMD-} ]]; then
                        nice -n ${WSPR_CMD_NICE_LEVEL} ${WD_NOISE_TOOLS_CMD} c2noise ${c2_filename} > ${c2_filename}.out 2> ${c2_filename}.stderr
                    else
                        nice -n ${WSPR_CMD_NICE_LEVEL} python3 ${C2_FFT_CMD} ${c2_filename} > ${c2_filename}.out 2> ${c2_filename}.stderr
                    fi
                    rc=$? ; if (( rc )); then
                        wd_logger 1 "ERROR: the C2 noise measurement of '${c2_filename}' => ${rc}:\n$(< ${c2_filename}.stderr)"
                        c2_fft_noise_level_float="0.0"
                    else
                        c2_fft_noise_level_float=$(< ${c2_filename}.out)
                    fi

                    fft_noise_level_float=$(bc <<< "scale=2;var=${c2_fft_noise_level_float};var+=${fft_nl_adjust};(var * 100)/100")
                    if [[ -z "${sdr_noise_level_adjust_float}" ]]; then

                        wd_logger 1 "fft_noise_level_float=${fft_noise_level_float} which is calculated from 'local fft_noise_level_float=\$(bc <<< 'scale=2;var=${c2_fft_noise_level_float};var+=${fft_nl_adjust};var/=1;var')"
                    else
                        ### sox has normalized the wav file level, so subtract from the measured FFT levels to compensate for the gain applied by sox
                        ### For KiwiSDRs, fft_nl_adjust (via cal_c2_correction) was calibrated on actual Kiwi hardware so it already includes the Kiwi +60 dB hardware gain.
                        ### Therefore, just like the RMS correction below, we must add +60 to sdr_noise_level_adjust_float before applying it to the FFT.
                        local fft_sdr_adjust=${sdr_noise_level_adjust_float}
                        if ! [[ $receiver_name =~ KA9Q ]]; then
                            fft_sdr_adjust=$( echo "scale=1;(${sdr_noise_level_adjust_float} + 60.0)" | bc )
                            wd_logger 1 "KiwiSDR: adjusting FFT sdr correction from ${sdr_noise_level_adjust_float} to ${fft_sdr_adjust} dB (+60 dB since fft_nl_adjust already includes Kiwi hardware gain)"
                        fi
                        local corrected_fft_noise_level_float
                        corrected_fft_noise_level_float=$( echo "scale=1;(${fft_noise_level_float} - ${fft_sdr_adjust})/1" | bc )
                        wd_logger 2 "Since fft_sdr_adjust=$fft_sdr_adjust, correct measured FFT noise from ${fft_noise_level_float} to ${corrected_fft_noise_level_float}"
                        fft_noise_level_float=${corrected_fft_noise_level_float}
                    fi
 
                    get_rms_levels  "sox_rms_noise_level_float" "rms_line" ${decoder_input_wav_filename} ${rms_nl_adjust}
                    rc=$? ; if (( rc )); then
                        wd_logger 1 "ERROR:  'get_rms_levels  sox_rms_noise_level_float rms_line ${decoder_input_wav_filename} ${rms_nl_adjust}' => ${rc}"
                        if [[ ${got_cpu_semaphore} == "yes" ]]; then
                            free_cpu
                            rc=$? ; if (( rc )); then
                            wd_logger 1 "ERROR: 'free_cpu' => ${rc}, but ignoring since we are aborting decoding because of a sox error"
                        else
                            wd_logger 1 "Put semaphore now that decoding is done"
                            fi
                        fi
                        return 1
                    fi
                    if [[ -n "${sdr_noise_level_adjust_float}" ]]; then
                        if ! [[ $receiver_name =~ KA9Q ]]; then
                            local kiwisdr_noise_level_adjust_float=$( echo "scale=1;(${sdr_noise_level_adjust_float} + 60.0)" | bc )
                            wd_logger 1 "KiwiSDRs are set for +60 dB audio channel gain, so subtract that from the levels reported by sox, so sdr_noise_level_adjust_float=$sdr_noise_level_adjust_float => kiwisdr_noise_level_adjust_float=$kiwisdr_noise_level_adjust_float"
                            sdr_noise_level_adjust_float=$kiwisdr_noise_level_adjust_float
                        fi
                        local corrected_sox_rms_noise_level_float
                        corrected_sox_rms_noise_level_float=$( echo "scale=1;(${sox_rms_noise_level_float} - ${sdr_noise_level_adjust_float})/1" | bc )
                        wd_logger 2 "Correcting measured FFT noise from ${sox_rms_noise_level_float} to ${corrected_sox_rms_noise_level_float}"
                        sox_rms_noise_level_float=${corrected_sox_rms_noise_level_float}

                        wd_logger 2 "Sox reports rms_line '${rms_line}'"
                        local adjusted_rms_line=""
                        for rms_value_float in ${rms_line} ; do
                            local adjusted_rms_value_float
                            adjusted_rms_value_float=$(echo "scale=2;(${rms_value_float} - ${sdr_noise_level_adjust_float})/1" | bc )
                            adjusted_rms_line="${adjusted_rms_line} ${adjusted_rms_value_float}"
                        done
                        wd_logger 1 "Adjusted rms_line to '${adjusted_rms_line}'"
                        rms_line="${adjusted_rms_line}"
                    fi
                    wd_logger 1 "sox_rms_noise_level_float=${sox_rms_noise_level_float}"

                    ### === KA9Q/RX888 noise calibration ===
                    ### The sox noise calibration (cal_rms_offset=-50.4, cal_c2_correction, the +60 gain) was derived for a
                    ### KiwiSDR at --agc-gain=60 (G3ZIL/AI6VN 2019); it is NOT calibrated for the RX888 chain and over-reads by a
                    ### band-dependent ~5-10 dB.  Preferred fix: per-band offsets measured against a co-located calibrated KiwiSDR
                    ### (KIWI treated as truth), with separate RMS and C2 corrections (KA9Q_*_CAL_OFFSET[] in WD.conf).
                    ### Alternative: KA9Q_USE_RADIOD_N0=yes reports radiod's calibrated N0 directly (needs metadump status checking).
                    if [[ ${receiver_name} =~ ^KA9Q && ${KA9Q_USE_BAND_CAL:-yes} == "yes" ]]; then
                        local rms_off="${KA9Q_RMS_CAL_OFFSET[${receiver_band}]:-0}"
                        local c2_off="${KA9Q_C2_CAL_OFFSET[${receiver_band}]:-0}"
                        if [[ "${rms_off}" != "0" || "${c2_off}" != "0" ]]; then
                            wd_logger 1 "KA9Q_USE_BAND_CAL: band ${receiver_band} rms_offset=${rms_off} c2_offset=${c2_off}; correcting C2=${fft_noise_level_float} RMS=${sox_rms_noise_level_float}"
                            fft_noise_level_float=$( echo "scale=1; (${fft_noise_level_float} + ${c2_off})/1" | bc )
                            sox_rms_noise_level_float=$( echo "scale=1; (${sox_rms_noise_level_float} + ${rms_off})/1" | bc )
                            local -a _rms_in=( ${rms_line} ) _rms_out=()                              ### apply the RMS offset to all sox fields (12 signal-level stats + RMS_noise)
                            local _v
                            for _v in "${_rms_in[@]}"; do _rms_out+=( "$( echo "scale=2; (${_v} + ${rms_off})/1" | bc )" ); done
                            rms_line="${_rms_out[*]}"
                        else
                            wd_logger 1 "KA9Q_USE_BAND_CAL=yes but no KA9Q_*_CAL_OFFSET defined for band '${receiver_band}'; leaving sox noise uncorrected"
                        fi
                    elif [[ ${receiver_name} =~ ^KA9Q && ${KA9Q_USE_RADIOD_N0:-no} == "yes" ]]; then
                        if is_a_float "${ka9q_n0_float}" && [[ $(bc <<< "${ka9q_n0_float} > -900") == "1" ]]; then
                            local ka9q_reported_noise=$( echo "scale=1; (${ka9q_n0_float} + ${KA9Q_N0_CAL_OFFSET_DB:-0.0})/1" | bc )
                            wd_logger 1 "KA9Q_USE_RADIOD_N0: replaced sox noise (RMS=${sox_rms_noise_level_float}, C2=${fft_noise_level_float}) with radiod N0=${ka9q_n0_float} + ${KA9Q_N0_CAL_OFFSET_DB:-0.0} => ${ka9q_reported_noise} dBm/Hz"
                            fft_noise_level_float=${ka9q_reported_noise}
                            sox_rms_noise_level_float=${ka9q_reported_noise}
                            local -a _rms_line_arr=( ${rms_line} )
                            _rms_line_arr[$(( ${#_rms_line_arr[@]} - 1 ))]=${ka9q_reported_noise}
                            rms_line="${_rms_line_arr[*]}"
                        else
                            wd_logger 1 "KA9Q_USE_RADIOD_N0=yes but ka9q_n0_float='${ka9q_n0_float}' is invalid - is KA9Q_METADUMP_STATUS_CHECKING_ENABLED=yes?  Keeping sox-derived noise."
                        fi
                    fi

                    ### The two noise levels and the count of A/D overloads will be added to the extended spots record
                    sox_signals_rms_fft_and_overload_info="${rms_line} ${fft_noise_level_float} ${new_sdr_overloads_count}"

                   wd_logger 1 "After $(( SECONDS - start_time )) seconds: For mode W_${returned_seconds}: reporting sox_signals_rms_fft_and_overload_info='${sox_signals_rms_fft_and_overload_info}'"
                fi

                processed_wav_files="yes"
            fi

            if [[ " ${receiver_modes_list[*]} " =~ " F${returned_minutes} " ]]; then
                ### Check for FST4W spots in the wav file

                local decode_dir="F_${returned_seconds}"
                local decode_dir_path=$(realpath ${decode_dir})
                mkdir -p ${decode_dir_path}
                ### For every FST4W spot jt9 also appends 12 kB of spectrum data to fort.52.  Nothing reads it, and it grew without limit in /dev/shm (5 GB at N2YCH after 59 days)
                rm -f ${decode_dir_path}/decoded.txt ${decode_dir_path}/fort.52
                decoder_fine_freq_flag "${JT9_CMD}" "--help" "--fine-freq" "--fine-freq"
                local jt9_fine_freq="${DECODER_FINE_FREQ_FLAG}"
                wd_logger 1 "FST4W decode a ${returned_seconds} second wav file by running cmd: '${JT9_CMD} -a ${decode_dir_path} --fst4w ${jt9_fine_freq} -p ${returned_seconds} -f 1500 -F 100 ${decoder_input_wav_filename}  >& jt9_output.txt'"

                touch ${decode_dir_path}/plotspec ${decode_dir_path}/decdata        ### Instructs jt9 to output spectral width information to jt9_output.txt and append extended resolution spot lines to fst4_decodes.dat 
                local old_fst4_decodes_dat_last_spot
                if [[ ! -s ${decode_dir_path}/fst4_decodes.dat ]] ; then
                    wd_logger 2 "There is no file '${decode_dir_path}/fst4_decodes.dat', so there have been no previous successful FST4W decodes"
                    old_fst4_decodes_dat_last_spot=""
                else
                    old_fst4_decodes_dat_last_spot=$(tail -n 1 ${decode_dir_path}/fst4_decodes.dat)
                    wd_logger 2 "Found last spot previously decoded which is found in file '${decode_dir_path}/fst4_decodes.dat':\n${old_fst4_decodes_dat_last_spot}"
                fi

                local start_time=${SECONDS}
                local decode_start_epoch=${EPOCHSECONDS}
                ln ${decoder_input_wav_filepath} ${decode_dir_path}/${decoder_input_wav_filename}
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: 'ln ${decoder_input_wav_filepath} ${decode_dir_path}/${decoder_input_wav_filename}' => ${rc}"   ### This will be logged in the './F_xxx' sub directory
                else
                    wd_decoders_refresh
                    ### Don't linger in that F_xxx subdir, since wd_logger ... would get logged there
                    cd ${decode_dir_path}
                    local jt9_timeout_secs=${WSPRD_TIMEOUT_SECS-110}
                    (( returned_seconds > 120 )) && jt9_timeout_secs=${WD_LONG_DECODE_TIMEOUT_SECS}     ### An F5/F15/F30 packet is not racing a 2 minute cycle
                    timeout ${jt9_timeout_secs} nice -n ${JT9_CMD_NICE_LEVEL} ${JT9_CMD} -a ${decode_dir_path} -p ${returned_seconds} --fst4w ${jt9_fine_freq} -p ${returned_seconds} -f 1500 -F 100 ${decoder_input_wav_filename} >& jt9_output.txt
                    rc=$?
                    cd - >& /dev/null
                    ### Out of the subdir
                fi
                local rc1
                wd_rm ${decode_dir_path}/${decoder_input_wav_filename}
                rc1=$? ; if (( rc1 )); then
                    wd_logger 1 "ERROR: 'wd_rm ${decode_dir_path}/${decoder_input_wav_filename}' => ${rc1}"
                fi

                ### File the outcome with the decode-health ledger.  rc=124 means the 'timeout' killed jt9
                ### before it finished, so this cycle reported no spots (see WD_LONG_DECODE_TIMEOUT_SECS).
                wd_decode_health_record "${receiver_name}" "${receiver_band}" "F_${returned_seconds}" \
                    "$( wd_decode_health_epoch_from_filename ${wav_files_list[0]} )" "${returned_seconds}" \
                    "${decode_start_epoch}" "$(( SECONDS - start_time ))" "${rc}"

                if (( rc )); then
                    wd_logger 1 "ERROR: After $(( SECONDS - start_time )) seconds: cmd '${JT9_CMD} -a ${decode_dir_path} --fst4w  -p ${returned_seconds} -f 1500 -F 100 '${decoder_input_wav_filename}' >& jt9_output.txt' => ${rc}"
                else
                    ### jt9 succeeded 
                    if [[ ! -s ${decode_dir_path}/decoded.txt ]]; then
                        wd_logger 2 "FST4W found no spots after $(( SECONDS - start_time )) seconds"
                    else
                        ### jt9 found spots
                        local spot_date="${decoder_input_wav_filename:0:6}"
                        local spot_time="${decoder_input_wav_filename:7:4}"
                        local pkt_mode=$(( ${returned_minutes} + 1 ))  ### FST4W packet length in minutes reported to WD are 'packet_minutes + 1', i.e. 3 => FST4W-120,  6 => FST4W-300, ...
                        if [[ -n "${sox_signals_rms_fft_and_overload_info}" ]]; then
                            ### This wav was processed by wsprd, so 'wsprd' created rms_noise, fft_noise and ov_count data.  But the mode field must be incremented to mark this as an FST4W spot
                            wd_logger 2 "FST4W spot lines can include the noise level information '${sox_signals_rms_fft_and_overload_info}' which was just generated by wsprd"
                        else
                            ### This wav file was not processed by 'wsprd', so there is no sox signal_level, rms_noise, fft_noise, or ov_count data 
                            wd_logger 1 "FST4W spot lines have no noise level information from a wsprd decode, so use filler noise level values of -999.0"
                            sox_signals_rms_fft_and_overload_info="-999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 -999.0 0"
                            sox_rms_noise_level_float="-999.0"
                            fft_noise_level_float="-999.0"
                        fi

                        ### Get new high resolution spot lines appended by jt9 to fst4_decodes.dat, a log file like ALL_WSPR.TXT where jt9 appends spot lines
                        > ${decode_dir_path}/high_res_fst4w_spots.txt          ### create or truncate 
                        if [[ ! -s ${decode_dir_path}/fst4_decodes.dat ]]; then
                            wd_logger  1 "ERROR: jt9 found the spots written to file '${decode_dir_path}/decoded.txt', but can't find the file or spot lines in the file '${decode_dir_path}/fst4_decodes.dat'"
                        else
                            wd_logger  2 "Extracting new FST4W spots expected to be in '${decode_dir_path}/fst4_decodes.dat'"
                            if [[ -z "${old_fst4_decodes_dat_last_spot}" ]]; then
                                wd_logger 1 "There were no old FST4W spots, so all spots in ${decode_dir_path}/fst4_decodes.dat are new spots:\n$(<${decode_dir_path}/fst4_decodes.dat)"
                                ### This sed expression fixes lines output by jt9 where the $16 = 'sync' value overflows the width of the  wh
                                sed 's/./& /56;s/\*\*\*\*\*\*\*\*\*/999999.99/' ${decode_dir_path}/fst4_decodes.dat > ${decode_dir_path}/new_fst4w_decodes.dat 
                            else
                                grep -A 100000 "${old_fst4_decodes_dat_last_spot}" ${decode_dir_path}/fst4_decodes.dat > ${decode_dir_path}/last_and_new_fst4w_decodes.dat
                                rc=$? ; if (( rc )); then
                                    wd_logger 1 "ERROR: 'grep -A 100000 \"${old_fst4_decodes_dat_last_spot}\" ${decode_dir_path}/fst4_decodes.dat > ${decode_dir_path}/last_and_new_fst4w_decodes.dat' => ${rc}"
                                else
                                    grep -v "${old_fst4_decodes_dat_last_spot}" ${decode_dir_path}/last_and_new_fst4w_decodes.dat > ${decode_dir_path}/new_fst4w_decodes.dat
                                    rc=$? ; if (( rc )); then
                                        wd_logger 1 "ERROR: can't find expected new FST4W high res spot lines in ${decode_dir_path}/last_and_new_fst4w_decodes.dat"
                                    else
                                        wd_logger 2 "Found these newly decoded FST4W high res spot lines:\n$(< ${decode_dir_path}/new_fst4w_decodes.dat)"
                                        ### This sed expression fixes lines output by jt9 where the $16 = 'sync' value overflows the width of the field and as a result mereges with field $14.
                                        sed -i 's/./& /56;s/\*\*\*\*\*\*\*\*\*/999999.99/' ${decode_dir_path}/new_fst4w_decodes.dat 
                                    fi
                                fi
                            fi
                            ### Flush useless '<...>' spots with those unrefereenced hashed tx calls from the  low resolution spots found in ${decode_dir_path}/decoded.txt
                            if  grep -q -F "<...>" ${decode_dir_path}/new_fst4w_decodes.dat ; then
                                wd_logger  1 "Found one or more  '<...>' FST4W spots in the high resolution spots file.  Filtering them out"
                                grep -v  -F "<...>" ${decode_dir_path}/new_fst4w_decodes.dat > ${decode_dir_path}/decoded.tmp
                                mv ${decode_dir_path}/decoded.tmp ${decode_dir_path}/new_fst4w_decodes.dat
                            fi
                            if [[ ! -s ${decode_dir_path}/new_fst4w_decodes.dat ]]; then
                                wd_logger 2 "Found no new FST4W high res spots after filtering out '<...>' spots:\n$(< ${decode_dir_path}/new_fst4w_decodes.dat)"
                            fi
                            ### Fields in the FST4W fst4-decodes.dat file as of October 2022 in v2.5.4
                            ### Thanks to Gwyn G3ZIL
                            ###
                            ### field #     name        description                                 map to wd_spots_s field
                            ###
                            ### 1           nutc        UTC time only, no date, 00hhss
                            ### 2           icand       Spectral peaks that may be spots are
                            ###                         given a 'candidate' number on a first
                            ###                         pass for subsequent attempt at
                            ###                         decoding. Vital for getting data internal
                            ###                         to the program, but no value externally.
                            ### 3           itry        Internal, use only, mostly 1
                            ### 4           nsyncoh     Internal, set to 8, never changed
                            ### 5           iaptype     Internal, set to 0 for FST4W other
                            ###                         values for FST4
                            ### 6           ijitter     Internal, if ntype=1 always 0
                            ### 7           npct        Noise blanker %, FST4 only
                            ### 8           ntype       Values 1,2 seen, not clear what this is
                            ### 9           Keff        Internal, set to 66
                            ### 10          nsync_qual  Sync quality                                sync_quality
                            ### 11          nharderrors Number of hard errors when decode           nhardmin
                            ### 12          dmin        Internal, set to 0 not clear if it changes
                            ### 13          nhp         Internal, 'hard errors with respect to
                            ###                         N=1 soft symbols'
                            ### 14          hd          Internal, weighted distance with
                            ###                         respect to N=1 symbols
                            ### 15          sync        Internal, sync power for a complex
                            ###                         downsampled FST4W signal
                            ### 16          xsnr        SNR with 0.1 dB resolution                  SNR
                            ### 17          xdt         time difference                             dt
                            ### 18          fsig        Baseband spot frequency                     freq after conversion
                            ### 19          w50         Spectral width at 50% level (Hz)            metric (repurposed)
                            ### 20          trim(msg)   tx_call                                     tx_call
                            ### 21                      tx_grid                                     tx_grid
                            ### 22                      tx_dBm                                      tx_dBm

                            ### Format the 
                            ### We want to map  the 21 or 22 fields in the /new_fst4w_decodes.dat file into lines with the format of wsprd's out
                            ### This is the format of WSJT-x v 2.2+ spot lines in ALL_WSPR.TXT
                            ###  fprintf(fall_wspr,    "%6s    %4s    %3.0f    %5.2f    %11.7f    %-22s            %2d    %5.2f     %2d        %2d     %4d        %2d        %3d        %5u    %5d \n",
                            ###                         date,   time,  snr,     dt,      freq,     message, (int)drift,    sync, ipass+1, blocksize, jitter, decodetype, nhardmin, cycles/81, metric);
                            awk -v spot_date=${spot_date} -v spot_time=${spot_time} -v wav_file_freq_hz=${wav_file_freq_hz}  -v pkt_mode=${pkt_mode} \
                                    'NF == 21 || NF == 22 {printf "%6s %4s %5.1f %5.2f %14.9f %-22s 0 %2d     0   0   0   0   %2d   0   0 %6.3f %s\n", spot_date, spot_time, $16, $17, (wav_file_freq_hz + $18) / 1000000, $20 " " $21 " " $22, $10, $11, $19, pkt_mode}' \
                                    ${decode_dir_path}/new_fst4w_decodes.dat > ${decode_dir_path}/hi_res_fst4w_type1_and_type3_spots.txt
                            if [[ -s ${decode_dir_path}/hi_res_fst4w_type1_and_type3_spots.txt ]]; then
                                wd_logger  2 "Reformatted high resolution FST4W type 1 and/or type 3 spots to:\n$(<${decode_dir_path}/hi_res_fst4w_type1_and_type3_spots.txt)"
                            else
                                wd_logger  1 "ERROR: Failed to reformat these high resolution FST4W spots:\n$(<${decode_dir_path}/new_fst4w_decodes.dat)"
                            fi
                            cat ${decode_dir_path}/hi_res_fst4w_type1_and_type3_spots.txt > ${decode_dir_path}/high_res_fst4w_spots.txt       ### maybe add type 2 spots when/if they are needed
                        fi
                        truncate_file ${decode_dir_path}/fst4_decodes.dat  100000        ### Limit the file which caches old decodes to 100 KBytes

                        ### Format the low resolution FST4W spot lines (if any) for upload to wsprnet and wsprdaemon
                        > ${decode_dir_path}/low_res_fst4w_spots.txt        ### create or trucate 
                        if [[ ! -s ${decode_dir_path}/jt9_output.txt ]]; then
                            wd_logger  1 "Found no low res FST4W spot lines in '${decode_dir_path}/jt9_output.txt'"
                        else
                            ### Flush useless '<...>' spots with those unrefereenced hashed tx calls from the  low resolution spots found in ${decode_dir_path}/decoded.txt
                            if  grep -v -F "<...>" ${decode_dir_path}/jt9_output.txt > ${decode_dir_path}/decoded.tmp; then
                                wd_logger  2 "Found some low res FST4W spot lines in '${decode_dir_path}/jt9_output.txt':\n$(< ${decode_dir_path}/jt9_output.txt)"
                                mv ${decode_dir_path}/decoded.tmp ${decode_dir_path}/jt9_output.txt
                            fi
                            if [[ ! -s ${decode_dir_path}/jt9_output.txt ]]; then
                                wd_logger  1 "After filtering out '<...>' spot lines, found no low res FST4W spot lines in '${decode_dir_path}/jt9_output.txt'"
                            else
                                wd_logger  2 "Formatting $(wc -l < ${decode_dir_path}/jt9_output.txt) spots found in '${decode_dir_path}/jt9_output.txt'"
                                 # In WSJT-x v 2.2+, the wsprd decoder was enhanced.  That new wsprd can be detected because it outputs 17 fields to each line of ALL_WSPR.TXT
                                 #    fprintf(fall_wspr,    "%6s    %4s    %3.0f    %5.2f    %11.7f    %-22s            %2d    %5.2f     %2d        %2d     %4d        %2d        %3d        %5u    %5d \n",
                                 #                         date,   time,  snr,     dt,      freq,     message, (int)drift,    sync, ipass+1, blocksize, jitter, decodetype, nhardmin, cycles/81, metric);
                                 # jt9 outputs spots to decoded.txt    in this format:
                                 #          $1    $2   $3  $4     $5,  $6,  ...
                                 #         HHMM,  ?,  SNR, dt, freq_hz, ?  call/maiden/pwr      "FST"
                                 # jt9 outputs spots of jt9_output.txt in this format:
                                 #          $1    $2  $3    $4      $5   ...                     $NF
                                 #         HHMM, SNR, dt, freq_hz, "`", call/maiden/pwr          spectral_width in hz (.e.g: .0123)
                                awk -v spot_date=${spot_date} -v spot_time=${spot_time} -v wav_file_freq_hz=${wav_file_freq_hz}  -v pkt_mode=${pkt_mode} \
                                    'NF == 9 {printf "%6s %4s %3d %s %11.6f %s 0 0 0 0 0 0 0 0 %5d %s\n", spot_date, spot_time, $2, $3, (wav_file_freq_hz + $4) / 1000000, substr($0, 23, 32), ($NF * 1000), pkt_mode}' \
                                         ${decode_dir_path}/jt9_output.txt > ${decode_dir_path}/fst4w_type1_and_type3_spots.txt
                                if [[ -s ${decode_dir_path}/fst4w_type1_and_type3_spots.txt ]]; then
                                    wd_logger  2 "Found FST4W type 1 and/or type 3 spots:\njt9's stdout:\n$(< ${decode_dir_path}/jt9_output.txt)\nFormated for upload:\n$(<${decode_dir_path}/fst4w_type1_and_type3_spots.txt)"
                                fi
                                > ${decode_dir_path}/fst4w_type2_spots.txt
                                awk -v spot_date=${spot_date} -v spot_time=${spot_time} -v wav_file_freq_hz=${wav_file_freq_hz}  -v pkt_mode=${pkt_mode} \
                                    'NF == 8  {printf "%6s %4s %3d %s %11.6f %s 0 0 0 0 0 0 0 0 %5d %s\n", spot_date, spot_time, $2, $3, (wav_file_freq_hz + $4) / 1000000, substr($0, 23, 32), ($NF * 1000),pkt_mode}' \
                                         ${decode_dir_path}/jt9_output.txt > ${decode_dir_path}/fst4w_type2_spots.txt
                                if [[ -s ${decode_dir_path}/fst4w_type2_spots.txt ]]; then
                                    wd_logger  1 "Found FST4W type 2 spots:\n$(<${decode_dir_path}/fst4w_type2_spots.txt)"
                                fi
                                > ${decode_dir_path}/fst4w_bad_spots.txt
                                awk -v spot_date=${spot_date} -v spot_time=${spot_time} -v wav_file_freq_hz=${wav_file_freq_hz}  -v pkt_mode=${pkt_mode} \
                                     'NF != 8  && NF != 9 && NF != 4 {printf "%6s %4s %3d %s %11.6f %s 0 0 0 0 0 0 0 0 %5d %s\n", spot_date, spot_time, $3, $4, (wav_file_freq_hz + $5) / 1000000, substr($0, 23, 32), ($NF * 1000), pkt_mode}' \
                                         ${decode_dir_path}/jt9_output.txt > ${decode_dir_path}/fst4w_bad_spots.txt
                                if [[ -s ${decode_dir_path}/fst4w_bad_spots.txt ]]; then
                                    wd_logger  2 "ERROR: Dumping bad FST4W spots (i.e. NF != 9 or 10):\n$(<${decode_dir_path}/fst4w_bad_spots.txt)"
                                fi
                                cat ${decode_dir_path}/fst4w_type1_and_type3_spots.txt ${decode_dir_path}/fst4w_type2_spots.txt > ${decode_dir_path}/low_res_fst4w_spots.txt
                                wd_logger  2 "Found low res FST4W spots:\n$(< ${decode_dir_path}/low_res_fst4w_spots.txt)"
                          fi
                        fi
                        ### Done formatting low res FST4W spots

                        ### Log the spots we have found.
                        if [[ -s ${decode_dir_path}/decoded.txt ]]; then
                            ### We use the spot information in jt9_output.txt which includes the sprectral width, so don't normally log it
                            wd_logger  2 "FST4W spots in decoded.txt:          \n$(awk '{printf "%d FIELDS: %s\n", NF, $0}' ${decode_dir_path}/decoded.txt)"
                        fi
                        if [[ -s ${decode_dir_path}/low_res_fst4w_spots.txt ]]; then
                            wd_logger  2 "The formatted FST4W  low resolution spots found in '${decode_dir_path}/low_res_fst4w_spots.txt':\n$(< ${decode_dir_path}/low_res_fst4w_spots.txt)"
                        fi
                        if [[ -s ${decode_dir_path}/high_res_fst4w_spots.txt ]] ; then
                            wd_logger  2 "The formatted FST4W high resolution spots found in '${decode_dir_path}/high_res_fst4w_spots.txt':\n$(< ${decode_dir_path}/high_res_fst4w_spots.txt)"
                        fi

                        ### Add any FST4W spots found and formatted above to the file 'decodes_cache.txt' which will be queued to posting daemon
                        if [[ ! -s ${decode_dir_path}/high_res_fst4w_spots.txt ]]; then
                            wd_logger 1 "After filtering and reformating, found no valid FST4W spots"
                        else
                            wd_logger 1 "Queuing $(wc -l < ${decode_dir_path}/high_res_fst4w_spots.txt) FST4W high res mode ${pkt_mode} spots after $(( SECONDS - start_time )) seconds which were formatted into uploadable spot lines:\n$( < ${decode_dir_path}/high_res_fst4w_spots.txt )"
                            cat ${decode_dir_path}/high_res_fst4w_spots.txt >> decodes_cache.txt
                        fi
                    fi
                fi
                processed_wav_files="yes"
            fi

            if [[ ${got_cpu_semaphore} == "yes" ]]; then
                free_cpu
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: 'free_cpu' => ${rc}, but ignoring since decoding is done"
                else
                    wd_logger 1 "Put semaphore now that decoding is done"
                fi
            fi

            ### Check the value of ARCHIVE_WAV_FILES in the conf file each time we are finished decoding
            local config_archive_wav_files
            get_config_file_variable config_archive_wav_files "ARCHIVE_WAV_FILES"

            if [[ "${config_archive_wav_files}" != "yes" ]]; then
                local rc
                wd_rm ${decoder_input_wav_filepath}
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: 'wd_rm ${decoder_input_wav_filepath}' => ${rc}"
                fi
            else
                ### Queue the wav file to a directory in the /dev/shrm/wsprdaemon file system.  The watchdog daemon calls a function every odd minute which
                ### Compresses those wav files into files which are saved in non-volatile storage under ~/wsprdaemon
                if archive_wav_file ${decoder_input_wav_filepath} ${receiver_name} ${receiver_band} ; then
                    wd_logger 1 "Archived wav file ${decoder_input_wav_filepath} ${receiver_name} ${receiver_band}"
                else
                    wd_logger 1 "ERROR: 'archive_wav_file ${decoder_input_wav_filepath} ${receiver_name} ${receiver_band}' => $?"
                fi
            fi
            if [[ ${processed_wav_files} == "yes" ]]; then 
                wd_logger 2 "Processed files '${wav_files}' concatenated into '${decoder_input_wav_filename}' for packet of length ${returned_seconds} seconds"
            else
                wd_logger 1 "ERROR: created a wav file of ${returned_seconds}, but the conf file didn't specify a mode for that length"
            fi

            ### Obtain wav and ADC overlaod information so they can be appended to the spot lines
            wd_logger 2 "Flushing wav stats file ${decoder_input_wav_filepath}.stats"
            if [[ -f ${decoder_input_wav_filepath}.stats ]]; then
                wd_rm ${decoder_input_wav_filepath}.stats
                rc=$? ; if (( rc )); then
                    wd_logger 1 "ERROR: 'wd_rm ${decoder_input_wav_filepath}.stats' => ${rc}"
                fi
            fi

            ### Record the 12 signal levels + rms_noise + fft_noise + new_overloads to the ../signal_levels/...csv log files
            local wspr_decode_capture_date=${wav_files_list[0]##*/}
                  wspr_decode_capture_date=${wspr_decode_capture_date%T*}
                  wspr_decode_capture_date=${wspr_decode_capture_date:2:6}      ## chop off the '20' from the front to get YYMMDD
            local wspr_decode_capture_time=${wav_files_list[0]##*/}
                  wspr_decode_capture_time=${wspr_decode_capture_time#*T}
                  wspr_decode_capture_time=${wspr_decode_capture_time:0:4}
            local wspr_decode_capture_freq_hz=${wav_files_list[0]##*Z_}
                  wspr_decode_capture_freq_hz=${wspr_decode_capture_freq_hz%_*}
                  wspr_decode_capture_freq_hz=$( bc <<< "${wspr_decode_capture_freq_hz} + (${rx_khz_offset} * 1000)" )

            ### Log the noise for the noise_plot which generates the graphs, and create a time-stamped file with all the noise data for upload to wsprdaemon.org
            wd_logger 2 "Execute: queue_noise_signal_levels_to_wsprdaemon  '${wspr_decode_capture_date}' '${wspr_decode_capture_time}' '${sox_signals_rms_fft_and_overload_info}' '${wspr_decode_capture_freq_hz}' '${signal_levels_log_file}' '${wsprdaemon_noise_queue_directory}'"
            queue_noise_signal_levels_to_wsprdaemon  ${wspr_decode_capture_date} ${wspr_decode_capture_time} "${sox_signals_rms_fft_and_overload_info}" ${wspr_decode_capture_freq_hz} ${signal_levels_log_file} ${wsprdaemon_noise_queue_directory}

            ### Record the spots in decodes_cache.txt plus the sox_signals_rms_fft_and_overload_info to wsprdaemon.org
            ### The start time and frequency of the spot lineszz will be extracted from the first wav file of the wav file list
            wd_logger 2 "Execute: create_enhanced_spots_file_and_queue_to_posting_daemon   'decodes_cache.txt' '${wspr_decode_capture_date}' '${wspr_decode_capture_time}' '${sox_rms_noise_level_float}' '${fft_noise_level_float}' '${new_sdr_overloads_count}' '${receiver_call}' '${receiver_grid}' '${freq_adj_mhz}'"
            create_enhanced_spots_file_and_queue_to_posting_daemon   "decodes_cache.txt" ${wspr_decode_capture_date} ${wspr_decode_capture_time} "${sox_rms_noise_level_float}" "${fft_noise_level_float}" "${new_sdr_overloads_count}" ${receiver_call} ${receiver_grid} ${freq_adj_mhz}
        done
        sleep 1
    done
}

declare DECODING_DAEMON_PID_FILE=decoding_daemon.pid
declare DECODING_DAEMON_LOG_FILE=decoding_daemon.log
function spawn_decoding_daemon() {
    local receiver_name=$1
    local receiver_band=$2
    local receiver_modes=$3

    wd_logger 2 "Starting with args  '${receiver_name},${receiver_band},${receiver_modes}'"
    local decoding_dir=$(get_decoding_dir_path ${receiver_name} ${receiver_band})

    mkdir -p ${decoding_dir}/${DECODING_CLIENTS_SUBDIR}     ### The posting_daemon() should have created this already
    cd ${decoding_dir}
    local decoding_pid
    if [[ -f ${DECODING_DAEMON_PID_FILE} ]] ; then
        local decoding_pid=$(< ${DECODING_DAEMON_PID_FILE})
        if pid_is_running ${decoding_pid} ; then
            wd_logger 2 "A decode job with pid ${decoding_pid} is already running, so nothing to do"
            return 0
        else
            wd_logger 1 "Found dead decode job"
            rm ${DECODING_DAEMON_PID_FILE}
        fi
    fi
    wd_logger 1 "Spawning decode daemon in $PWD"
    WD_LOGFILE=$( realpath ${DECODING_DAEMON_LOG_FILE} )  decoding_daemon ${receiver_name} ${receiver_band} ${receiver_modes} &
    echo $! > ${DECODING_DAEMON_PID_FILE}
    cd - > /dev/null
    wd_logger 1 "Finished.  Spawned new decode  job '${receiver_name},${receiver_band},${receiver_modes}' with PID '$!'"
    return 0
}

function kill_decoding_daemon() {
    local receiver_name=$1
    local receiver_band=$2
    local rc

    wd_logger 1 "Kill '${receiver_name},${receiver_band},${receiver_modes}'"

    local decoding_dir=$(get_decoding_dir_path ${receiver_name} ${receiver_band})

    if [[ ! -d ${decoding_dir} ]]; then
        wd_logger 1 "ERROR: ${decoding_dir} for '${receiver_name},${receiver_band},${receiver_modes}' does not exist"
        return 1
    fi

    local decoding_pid_file=${decoding_dir}/${DECODING_DAEMON_PID_FILE}
 
    if [[ ! -s ${decoding_pid_file} ]] ; then
        wd_logger 1 "ERROR: Decoding pid file '${decoding_pid_file} for '${receiver_name},${receiver_band},${receiver_modes}' does not exist or is empty"
        return 2
    fi
 
    local decoding_pid=$( < ${decoding_pid_file} )
    wd_rm ${decoding_pid_file}
    rc=$? ; if (( rc )); then
         cd - > /dev/null
        wd_logger 1 "ERROR: 'wd_rm ${decoding_pid_file}' => ${rc}"
        return 3
    fi

    wd_kill_and_wait_for_death  ${decoding_pid}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'wd_kill_and_wait_for_death ${decoding_pid}' => ${rc}"
        return 4
    fi
 
    kill_wav_recording_daemon ${receiver_name} ${receiver_band}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: 'kill_wav_recording_daemon ${receiver_name} ${receiver_band} => $?"
        return 5
    fi
    wd_logger 1 "Killed  $receiver_name ${receiver_band} => $?"
    return 0
}

###
function get_decoding_status() {
    local get_decoding_status_receiver_name=$1
    local get_decoding_status_receiver_band=$2
    local get_decoding_status_receiver_decoding_dir=$(get_decoding_dir_path ${get_decoding_status_receiver_name} ${get_decoding_status_receiver_band})
    local get_decoding_status_receiver_decoding_pid_file=${get_decoding_status_receiver_decoding_dir}/${DECODING_DAEMON_PID_FILE}

    if [[ ! -d ${get_decoding_status_receiver_decoding_dir} ]]; then
        [[ $verbosity -ge 0 ]] && echo "Never ran"
        return 1
    fi
    if [[ ! -f ${get_decoding_status_receiver_decoding_pid_file} ]]; then
        [[ $verbosity -ge 0 ]] && echo "No pid file"
        return 2
    fi
    local get_decoding_status_decode_pid=$( < ${get_decoding_status_receiver_decoding_pid_file})
    if ! pid_is_running ${get_decoding_status_decode_pid} ; then
        [[ $verbosity -ge 0 ]] && echo "ERROR: Got pid '${get_decoding_status_decode_pid}' from file, but it is not running"
        return 3
    fi
    echo "Pid = ${get_decoding_status_decode_pid}"
    return 0
}

### Tracks which decode jobs are currently running, so no more than a configured number run at once.
###
### A decoder claims a slot by creating a file named for its own PID and releases it by removing that file.
### Keying the slot to the holder's PID is what makes this self-healing: a decoder that is killed or exits
### between claim_cpu() and free_cpu() leaves a slot behind, and the next claim_cpu() reclaims it because
### the PID is gone.  The earlier design kept a single integer in ACTIVE_DECODING_CPU_COUNT_FILE, which only
### free_cpu() could decrement and only a holder could call -- so once the count reached the maximum nothing
### could ever be granted, nothing could ever be freed, and the throttle stayed wedged until the zombie
### killer in wd_kill_all_jobs() happened to call active_decoding_cpus_init().
declare ACTIVE_DECODING_CPU_DIR="${WSPRDAEMON_TMP_DIR}/recording.d"
mkdir -p ${ACTIVE_DECODING_CPU_DIR}   ### Just to be sure

declare ACTIVE_DECODING_CPU_SEMAPHORE_NAME="active_cpus"
declare ACTIVE_DECODING_CPU_COUNT_FILE="${ACTIVE_DECODING_CPU_DIR}/active_cpus_count"    ### Kept up to date for humans and 'wd' status; the slot files are what count
declare ACTIVE_DECODING_CPU_SLOT_DIR="${ACTIVE_DECODING_CPU_DIR}/active_cpus.d"          ### One file per running decode, named for the decoder's PID
declare ACTIVE_DECODING_CPU_SLOT_MAX_AGE=${ACTIVE_DECODING_CPU_SLOT_MAX_AGE-600}         ### Reclaim a slot held this long even if its PID is still alive, so PID reuse can't wedge the throttle
declare WD_CLAIMED_CPU_SLOT_FILE=""                                                      ### Set by claim_cpu() to the slot this process holds, cleared by free_cpu()

function active_decoding_cpus_init()
{
    rm -rf ${ACTIVE_DECODING_CPU_SLOT_DIR}
    mkdir -p ${ACTIVE_DECODING_CPU_SLOT_DIR}
    echo "0" > ${ACTIVE_DECODING_CPU_COUNT_FILE}
}

### Reclaims the slots of decoders which are no longer running and returns the number still held.
### Call this only while holding the ACTIVE_DECODING_CPU_SEMAPHORE_NAME mutex.
function active_decoding_cpus_prune()
{
    local __return_active_count_variable=$1
    local __live_slot_count=0
    local slot_file slot_pid slot_age

    mkdir -p ${ACTIVE_DECODING_CPU_SLOT_DIR}
    for slot_file in ${ACTIVE_DECODING_CPU_SLOT_DIR}/* ; do
        [[ -f ${slot_file} ]] || continue                ### The glob didn't match, so no slots are held
        slot_pid=${slot_file##*/}
        if ! kill -0 ${slot_pid} 2> /dev/null; then
            wd_logger 2 "Reclaiming decode slot ${slot_pid} whose decoder is no longer running"
            rm -f ${slot_file}
            continue
        fi
        slot_age=$(( EPOCHSECONDS - $(stat -c %Y ${slot_file} 2>/dev/null || echo ${EPOCHSECONDS}) ))
        if (( slot_age > ACTIVE_DECODING_CPU_SLOT_MAX_AGE )); then
            wd_logger 1 "WARNING: reclaiming decode slot ${slot_pid} held for ${slot_age} seconds, longer than ACTIVE_DECODING_CPU_SLOT_MAX_AGE=${ACTIVE_DECODING_CPU_SLOT_MAX_AGE}"
            rm -f ${slot_file}
            continue
        fi
        (( ++__live_slot_count ))
    done
    echo "${__live_slot_count}" > ${ACTIVE_DECODING_CPU_COUNT_FILE}
    eval ${__return_active_count_variable}=${__live_slot_count}
}

###
### Waits for one of 'semaphore_max_count' decode slots to come free and claims it.
### Returns 0 having claimed a slot, or 1 if 'semaphore_timeout' seconds passed without one coming free.
function claim_cpu()
{
    local semaphore_max_count=$1
    local semaphore_timeout=$2        ### How many seconds to wait
    local rc

    local end_epoch=$(( EPOCHSECONDS + semaphore_timeout ))

    WD_CLAIMED_CPU_SLOT_FILE=""

    wd_logger 2 "Starting an attempt to claim one of the ${semaphore_max_count} decode slots in ${ACTIVE_DECODING_CPU_SLOT_DIR}. Timeout after ${semaphore_timeout} seconds"

    while (( EPOCHSECONDS < end_epoch )); do
        wd_mutex_lock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}
        rc=$? ; if (( rc )) ; then
            wd_logger 2 "Timeout waiting for the ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} mutex within its default ${MUTEX_DEFAULT_TIMEOUT} seconds, so try again"
        else
            local active_count=0
            active_decoding_cpus_prune active_count

            local claimed_slot_file=""
            if (( active_count < semaphore_max_count )); then
                claimed_slot_file=${ACTIVE_DECODING_CPU_SLOT_DIR}/${BASHPID}
                touch ${claimed_slot_file}
                echo "$(( active_count + 1 ))" > ${ACTIVE_DECODING_CPU_COUNT_FILE}
            fi

            wd_mutex_unlock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}
            rc=$? ; if (( rc )) ; then
                wd_logger 1 "ERROR: unexpected error from 'wd_mutex_unlock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}' => ${rc}"
            fi

            if [[ -n "${claimed_slot_file}" ]]; then
                WD_CLAIMED_CPU_SLOT_FILE=${claimed_slot_file}
                wd_logger 2 "Claimed decode slot ${BASHPID}, since only ${active_count} of the ${semaphore_max_count} slots were in use"
                return 0
            fi
            wd_logger 2 "All ${semaphore_max_count} decode slots are in use, so sleep and try again"
        fi
        wd_logger 2 "Sleeping 1 second"
        sleep 1
    done
    wd_logger 2 "Timeout after ${semaphore_timeout} seconds while waiting for a free decode slot"
    return 1
}

### Releases the decode slot claimed by this process.
function free_cpu()
{
    local rc

    if [[ -z "${WD_CLAIMED_CPU_SLOT_FILE}" ]]; then
        wd_logger 1 "ERROR: called without holding a decode slot, so there is nothing to free"
        return 1
    fi
    local slot_file=${WD_CLAIMED_CPU_SLOT_FILE}
    WD_CLAIMED_CPU_SLOT_FILE=""

    wd_mutex_lock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}
    rc=$? ; if (( rc )) ; then
        ### No other process ever touches a slot file named for this PID, so it is safe to drop it without the
        ### mutex.  Stranding it here is what the old code did, and that is how the throttle used to wedge.
        rm -f ${slot_file}
        wd_logger 1 "WARNING: timeout waiting for the ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} mutex, so freed decode slot ${slot_file##*/} without it"
        return 1
    fi

    rm -f ${slot_file}
    local active_count=0
    active_decoding_cpus_prune active_count

    wd_mutex_unlock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}
    rc=$? ; if (( rc )); then
        wd_logger 1 "ERROR: unexpected error from 'wd_mutex_unlock ${ACTIVE_DECODING_CPU_SEMAPHORE_NAME} ${ACTIVE_DECODING_CPU_DIR}' => ${rc}, but the decode slot was freed"
        return 1
    fi
    wd_logger 2 "Freed decode slot ${slot_file##*/}, leaving ${active_count} slots in use"
    return 0
}
