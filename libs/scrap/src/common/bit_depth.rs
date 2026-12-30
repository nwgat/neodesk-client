use std::convert::TryFrom;

use hbb_common::message_proto::{video_frame, VideoFrame};

/// Stream metadata parsed from an HEVC SPS NAL unit or AV1 sequence header OBU.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct VideoStreamInfo {
    /// Encoded bit depth (e.g. 8, 10, 12), if detected.
    pub bit_depth: Option<u8>,
    /// True when HDR transfer characteristics (PQ = 16 or HLG = 18) are signaled.
    pub is_hdr: bool,
}

/// Detects encoded bit depth and HDR signaling from an HEVC SPS NAL unit
/// or an AV1 sequence header OBU carried in `frame`.
pub fn detect_video_stream_info(frame: &VideoFrame) -> Option<VideoStreamInfo> {
    match &frame.union {
        Some(video_frame::Union::H265s(frames)) => {
            for f in &frames.frames {
                if let Some(info) = parse_hevc_stream_info(&f.data) {
                    return Some(info);
                }
            }
            None
        }
        Some(video_frame::Union::Av1s(frames)) => {
            for f in &frames.frames {
                if let Some(info) = parse_av1_stream_info(&f.data) {
                    return Some(info);
                }
            }
            None
        }
        _ => None,
    }
}

/// Detects the encoded bit depth (e.g. 8, 10, 12) from an HEVC SPS NAL unit
/// or an AV1 sequence header OBU carried in `frame`.
pub fn detect_video_bit_depth(frame: &VideoFrame) -> Option<u8> {
    detect_video_stream_info(frame).and_then(|info| info.bit_depth)
}

#[inline]
fn is_hdr_transfer(tc: u32) -> bool {
    // ITU-T H.273 / H.265 / AV1: 16 = SMPTE ST 2084 (PQ), 18 = ARIB STD-B67 (HLG).
    matches!(tc, 16 | 18)
}

struct BitReader<'a> {
    data: &'a [u8],
    bit_pos: usize,
}

impl<'a> BitReader<'a> {
    fn new(data: &'a [u8]) -> Self {
        Self { data, bit_pos: 0 }
    }

    fn read_bit(&mut self) -> Option<u32> {
        let byte_idx = self.bit_pos / 8;
        let bit_idx = 7 - (self.bit_pos % 8);
        let b = *self.data.get(byte_idx)?;
        self.bit_pos += 1;
        Some(((b >> bit_idx) & 1) as u32)
    }

    fn read_bits(&mut self, n: usize) -> Option<u32> {
        if n > 32 {
            return None;
        }
        let mut val = 0u32;
        for _ in 0..n {
            val = (val << 1) | self.read_bit()?;
        }
        Some(val)
    }

    fn skip_bits(&mut self, n: usize) -> Option<()> {
        let end = self.bit_pos.checked_add(n)?;
        if end > self.data.len().checked_mul(8)? {
            return None;
        }
        self.bit_pos = end;
        Some(())
    }

    /// Exp-Golomb unsigned integer `ue(v)` (ITU-T H.265).
    fn read_ue(&mut self) -> Option<u32> {
        let mut zeros = 0usize;
        while self.read_bit()? == 0 {
            zeros += 1;
            if zeros > 31 {
                return None;
            }
        }
        if zeros == 0 {
            Some(0)
        } else {
            let suffix = self.read_bits(zeros)?;
            ((1u32 << zeros) - 1).checked_add(suffix)
        }
    }

    /// AV1 `uvlc()` (section 4.10.3).
    fn skip_uvlc(&mut self) -> Option<()> {
        let mut leading_zeros = 0usize;
        loop {
            let done = self.read_bit()?;
            if done != 0 {
                break;
            }
            leading_zeros += 1;
            if leading_zeros >= 32 {
                return Some(());
            }
        }
        self.skip_bits(leading_zeros)
    }
}

fn find_start_code(data: &[u8], from: usize) -> Option<(usize, usize)> {
    let mut i = from;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 {
            if data[i + 2] == 1 {
                return Some((i, i + 3));
            }
            if i + 4 <= data.len() && data[i + 2] == 0 && data[i + 3] == 1 {
                return Some((i, i + 4));
            }
        }
        i += 1;
    }
    None
}

fn unescape_rbsp(data: &[u8], max_out: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len().min(max_out));
    let mut zeros = 0usize;
    for &b in data {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        out.push(b);
        if out.len() >= max_out {
            break;
        }
        if b == 0 {
            zeros += 1;
        } else {
            zeros = 0;
        }
    }
    out
}

/// Parses bit depth and HDR transfer characteristics from an HEVC Annex-B SPS NAL unit (type 33).
pub fn parse_hevc_stream_info(data: &[u8]) -> Option<VideoStreamInfo> {
    let mut pos = 0;
    while let Some((_, nal_start)) = find_start_code(data, pos) {
        let nal_end = find_start_code(data, nal_start)
            .map(|(sc_start, _)| sc_start)
            .unwrap_or(data.len());
        let nal = &data[nal_start..nal_end];
        pos = nal_end;
        if nal.len() < 3 {
            continue;
        }
        let nal_type = (nal[0] >> 1) & 0x3f;
        if nal_type != 33 {
            continue;
        }
        let rbsp = unescape_rbsp(&nal[2..], 1024);
        if let Some(info) = parse_hevc_sps_rbsp(&rbsp) {
            return Some(info);
        }
    }
    None
}

/// Parses `bit_depth_luma_minus8 + 8` from an HEVC Annex-B SPS NAL unit (type 33).
pub fn parse_hevc_bit_depth(data: &[u8]) -> Option<u8> {
    parse_hevc_stream_info(data).and_then(|info| info.bit_depth)
}

fn skip_hevc_scaling_list_data(br: &mut BitReader<'_>) -> Option<()> {
    for size_id in 0..4usize {
        let step = if size_id == 3 { 3 } else { 1 };
        let mut matrix_id = 0usize;
        while matrix_id < 6 {
            let mode_flag = br.read_bit()? != 0;
            if !mode_flag {
                br.read_ue()?; // scaling_list_pred_matrix_id_delta
            } else {
                let coef_num = 64usize.min(1 << (4 + (size_id << 1)));
                if size_id > 1 {
                    br.read_ue()?; // scaling_list_dc_coef_minus8 (se(v))
                }
                for _ in 0..coef_num {
                    br.read_ue()?; // scaling_list_delta_coef (se(v))
                }
            }
            matrix_id += step;
        }
    }
    Some(())
}

fn parse_hevc_vui_hdr(br: &mut BitReader<'_>, max_sub_layers_minus1: usize) -> Option<bool> {
    let log2_max_poc_lsb_minus4 = br.read_ue()?;
    if log2_max_poc_lsb_minus4 > 12 {
        return None;
    }
    let sub_layer_ordering = br.read_bit()? != 0;
    let start = if sub_layer_ordering {
        0
    } else {
        max_sub_layers_minus1
    };
    for _ in start..=max_sub_layers_minus1 {
        br.read_ue()?; // sps_max_dec_pic_buffering_minus1
        br.read_ue()?; // sps_max_num_reorder_pics
        br.read_ue()?; // sps_max_latency_increase_plus1
    }
    br.read_ue()?; // log2_min_luma_coding_block_size_minus3
    br.read_ue()?; // log2_diff_max_min_luma_coding_block_size
    br.read_ue()?; // log2_min_luma_transform_block_size_minus2
    br.read_ue()?; // log2_diff_max_min_luma_transform_block_size
    br.read_ue()?; // max_transform_hierarchy_depth_inter
    br.read_ue()?; // max_transform_hierarchy_depth_intra

    if br.read_bit()? != 0 && br.read_bit()? != 0 {
        skip_hevc_scaling_list_data(br)?;
    }
    br.skip_bits(2)?; // amp_enabled_flag, sample_adaptive_offset_enabled_flag
    if br.read_bit()? != 0 {
        // pcm_enabled_flag
        br.skip_bits(8)?; // pcm_sample_bit_depth_luma/chroma_minus1
        br.read_ue()?; // log2_min_pcm_luma_coding_block_size_minus3
        br.read_ue()?; // log2_diff_max_min_pcm_luma_coding_block_size
        br.skip_bits(1)?; // pcm_loop_filter_disabled_flag
    }

    let num_st_rps = br.read_ue()? as usize;
    if num_st_rps > 64 {
        return None;
    }
    let mut num_delta_pocs = Vec::with_capacity(num_st_rps);
    for st_rps_idx in 0..num_st_rps {
        let inter_pred = st_rps_idx != 0 && br.read_bit()? != 0;
        if inter_pred {
            br.skip_bits(1)?; // delta_rps_sign
            br.read_ue()?; // abs_delta_rps_minus1
            let prev = num_delta_pocs[st_rps_idx - 1];
            let mut next = 0usize;
            for _ in 0..=prev {
                let used = br.read_bit()? != 0;
                let use_delta = if used { true } else { br.read_bit()? != 0 };
                if used || use_delta {
                    next += 1;
                }
            }
            num_delta_pocs.push(next);
        } else {
            let num_neg = br.read_ue()? as usize;
            let num_pos = br.read_ue()? as usize;
            if num_neg > 16 || num_pos > 16 {
                return None;
            }
            for _ in 0..num_neg {
                br.read_ue()?; // delta_poc_s0_minus1
                br.skip_bits(1)?; // used_by_curr_pic_s0_flag
            }
            for _ in 0..num_pos {
                br.read_ue()?; // delta_poc_s1_minus1
                br.skip_bits(1)?; // used_by_curr_pic_s1_flag
            }
            num_delta_pocs.push(num_neg + num_pos);
        }
    }

    if br.read_bit()? != 0 {
        // long_term_ref_pics_present_flag
        let num_lt = br.read_ue()? as usize;
        if num_lt > 32 {
            return None;
        }
        let lt_bits = (log2_max_poc_lsb_minus4 + 4) as usize;
        br.skip_bits(num_lt.checked_mul(lt_bits + 1)?)?;
    }
    br.skip_bits(2)?; // sps_temporal_mvp_enabled_flag, strong_intra_smoothing_enabled_flag
    if br.read_bit()? == 0 {
        // vui_parameters_present_flag
        return Some(false);
    }

    // vui_parameters()
    if br.read_bit()? != 0 {
        // aspect_ratio_info_present_flag
        let aspect_ratio_idc = br.read_bits(8)?;
        if aspect_ratio_idc == 255 {
            br.skip_bits(32)?; // sar_width, sar_height
        }
    }
    if br.read_bit()? != 0 {
        // overscan_info_present_flag
        br.skip_bits(1)?; // overscan_appropriate_flag
    }
    if br.read_bit()? == 0 {
        // video_signal_type_present_flag
        return Some(false);
    }
    br.skip_bits(4)?; // video_format (3), video_full_range_flag (1)
    if br.read_bit()? == 0 {
        // colour_description_present_flag
        return Some(false);
    }
    let _colour_primaries = br.read_bits(8)?;
    let transfer_characteristics = br.read_bits(8)?;
    Some(is_hdr_transfer(transfer_characteristics))
}

fn parse_hevc_sps_rbsp(rbsp: &[u8]) -> Option<VideoStreamInfo> {
    let mut br = BitReader::new(rbsp);
    br.skip_bits(4)?; // sps_video_parameter_set_id
    let max_sub_layers_minus1 = br.read_bits(3)? as usize;
    br.skip_bits(1)?; // sps_temporal_id_nesting_flag

    // profile_tier_level(1, max_sub_layers_minus1)
    br.skip_bits(2 + 1 + 5 + 32 + 48 + 8)?;
    if max_sub_layers_minus1 > 0 {
        let mut sub_profile = [false; 7];
        let mut sub_level = [false; 7];
        for i in 0..max_sub_layers_minus1 {
            sub_profile[i] = br.read_bit()? != 0;
            sub_level[i] = br.read_bit()? != 0;
        }
        br.skip_bits((8 - max_sub_layers_minus1) * 2)?;
        for i in 0..max_sub_layers_minus1 {
            if sub_profile[i] {
                br.skip_bits(2 + 1 + 5 + 32 + 48)?;
            }
            if sub_level[i] {
                br.skip_bits(8)?;
            }
        }
    }

    let _sps_seq_parameter_set_id = br.read_ue()?;
    let chroma_format_idc = br.read_ue()?;
    if chroma_format_idc > 3 {
        return None;
    }
    if chroma_format_idc == 3 {
        br.skip_bits(1)?; // separate_colour_plane_flag
    }
    let _pic_width_in_luma_samples = br.read_ue()?;
    let _pic_height_in_luma_samples = br.read_ue()?;
    if br.read_bit()? != 0 {
        // conformance_window_flag
        for _ in 0..4 {
            br.read_ue()?;
        }
    }
    let bit_depth_luma_minus8 = br.read_ue()?;
    let bit_depth_chroma_minus8 = br.read_ue()?;
    if bit_depth_luma_minus8 > 8 || bit_depth_chroma_minus8 > 8 {
        return None;
    }
    let bit_depth = (bit_depth_luma_minus8 + 8) as u8;
    let is_hdr = parse_hevc_vui_hdr(&mut br, max_sub_layers_minus1).unwrap_or(false);
    Some(VideoStreamInfo {
        bit_depth: Some(bit_depth),
        is_hdr,
    })
}

fn read_leb128(data: &[u8], pos: &mut usize) -> Option<usize> {
    let mut value: u64 = 0;
    for i in 0..8 {
        let byte = *data.get(*pos)?;
        *pos += 1;
        value |= ((byte & 0x7f) as u64) << (i * 7);
        if (byte & 0x80) == 0 {
            return usize::try_from(value).ok();
        }
    }
    None
}

/// Parses bit depth and HDR transfer characteristics from an AV1 sequence header OBU (type 1).
pub fn parse_av1_stream_info(data: &[u8]) -> Option<VideoStreamInfo> {
    let mut pos = 0;
    while pos < data.len() {
        let header = *data.get(pos)?;
        pos += 1;
        if (header & 0x80) != 0 {
            // obu_forbidden_bit must be 0
            return None;
        }
        let obu_type = (header >> 3) & 0x0f;
        let has_extension = (header & 0x04) != 0;
        let has_size = (header & 0x02) != 0;
        if has_extension {
            pos = pos.checked_add(1)?;
            if pos > data.len() {
                return None;
            }
        }
        let payload_end = if has_size {
            let size = read_leb128(data, &mut pos)?;
            let end = pos.checked_add(size)?;
            if end > data.len() {
                return None;
            }
            end
        } else {
            data.len()
        };
        if obu_type == 1 {
            return parse_av1_seq_header(&data[pos..payload_end]);
        }
        if !has_size {
            return None;
        }
        pos = payload_end;
    }
    None
}

/// Parses the bit depth from an AV1 sequence header OBU (type 1).
pub fn parse_av1_bit_depth(data: &[u8]) -> Option<u8> {
    parse_av1_stream_info(data).and_then(|info| info.bit_depth)
}

fn parse_av1_seq_header(payload: &[u8]) -> Option<VideoStreamInfo> {
    let mut br = BitReader::new(payload);
    let seq_profile = br.read_bits(3)?;
    let _still_picture = br.read_bit()?;
    let reduced_still_picture_header = br.read_bit()? != 0;

    if reduced_still_picture_header {
        br.skip_bits(5)?; // seq_level_idx[0]
    } else {
        let timing_info_present_flag = br.read_bit()? != 0;
        let mut decoder_model_info_present_flag = false;
        let mut buffer_delay_length_minus_1 = 0u32;
        if timing_info_present_flag {
            br.skip_bits(32 + 32)?; // num_units_in_display_tick, time_scale
            if br.read_bit()? != 0 {
                br.skip_uvlc()?; // num_ticks_per_picture_minus_1
            }
            decoder_model_info_present_flag = br.read_bit()? != 0;
            if decoder_model_info_present_flag {
                buffer_delay_length_minus_1 = br.read_bits(5)?;
                br.skip_bits(32 + 5 + 5)?;
            }
        }
        let initial_display_delay_present_flag = br.read_bit()? != 0;
        let operating_points_cnt_minus_1 = br.read_bits(5)?;
        for _ in 0..=operating_points_cnt_minus_1 {
            br.skip_bits(12)?; // operating_point_idc
            let seq_level_idx = br.read_bits(5)?;
            if seq_level_idx > 7 {
                br.skip_bits(1)?; // seq_tier
            }
            if decoder_model_info_present_flag && br.read_bit()? != 0 {
                let n = (buffer_delay_length_minus_1 + 1) as usize;
                br.skip_bits(n * 2 + 1)?;
            }
            if initial_display_delay_present_flag && br.read_bit()? != 0 {
                br.skip_bits(4)?; // initial_display_delay_minus_1
            }
        }
    }

    let frame_width_bits_minus_1 = br.read_bits(4)? as usize;
    let frame_height_bits_minus_1 = br.read_bits(4)? as usize;
    br.skip_bits((frame_width_bits_minus_1 + 1) + (frame_height_bits_minus_1 + 1))?;
    if !reduced_still_picture_header && br.read_bit()? != 0 {
        // frame_id_numbers_present_flag
        br.skip_bits(4 + 3)?;
    }
    // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter
    br.skip_bits(3)?;
    if !reduced_still_picture_header {
        // enable_interintra_compound, enable_masked_compound, enable_warped_motion, enable_dual_filter
        br.skip_bits(4)?;
        let enable_order_hint = br.read_bit()? != 0;
        if enable_order_hint {
            br.skip_bits(2)?; // enable_jnt_comp, enable_ref_frame_mvs
        }
        let seq_choose_screen_content_tools = br.read_bit()? != 0;
        let seq_force_screen_content_tools = if seq_choose_screen_content_tools {
            2
        } else {
            br.read_bit()?
        };
        if seq_force_screen_content_tools > 0 {
            let seq_choose_integer_mv = br.read_bit()? != 0;
            if !seq_choose_integer_mv {
                br.skip_bits(1)?;
            }
        }
        if enable_order_hint {
            br.skip_bits(3)?; // order_hint_bits_minus_1
        }
    }
    // enable_superres, enable_cdef, enable_restoration
    br.skip_bits(3)?;

    // color_config()
    let high_bitdepth = br.read_bit()? != 0;
    let bit_depth = if seq_profile == 2 && high_bitdepth {
        let twelve_bit = br.read_bit()? != 0;
        if twelve_bit {
            12
        } else {
            10
        }
    } else if seq_profile <= 2 {
        if high_bitdepth {
            10
        } else {
            8
        }
    } else {
        return None;
    };

    let is_hdr = (|| -> Option<bool> {
        if seq_profile != 1 {
            let _mono_chrome = br.read_bit()?;
        }
        if br.read_bit()? == 0 {
            // color_description_present_flag
            return Some(false);
        }
        let _color_primaries = br.read_bits(8)?;
        let transfer_characteristics = br.read_bits(8)?;
        Some(is_hdr_transfer(transfer_characteristics))
    })()
    .unwrap_or(false);

    Some(VideoStreamInfo {
        bit_depth: Some(bit_depth),
        is_hdr,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct BitWriter {
        bytes: Vec<u8>,
        cur: u8,
        bits: u8,
    }

    impl BitWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                cur: 0,
                bits: 0,
            }
        }

        fn write_bit(&mut self, bit: u32) {
            self.cur = (self.cur << 1) | ((bit & 1) as u8);
            self.bits += 1;
            if self.bits == 8 {
                self.bytes.push(self.cur);
                self.cur = 0;
                self.bits = 0;
            }
        }

        fn write_bits(&mut self, val: u32, n: usize) {
            for i in (0..n).rev() {
                self.write_bit((val >> i) & 1);
            }
        }

        fn write_ue(&mut self, val: u32) {
            let code_num = val + 1;
            let len = 32 - code_num.leading_zeros() as usize;
            for _ in 0..(len - 1) {
                self.write_bit(0);
            }
            self.write_bits(code_num, len);
        }

        fn finish(mut self) -> Vec<u8> {
            if self.bits > 0 {
                self.cur <<= 8 - self.bits;
                self.bytes.push(self.cur);
            }
            self.bytes
        }
    }

    fn build_hevc_sps_annex_b(
        profile_idc: u32,
        max_sub_layers_minus1: usize,
        conformance_window: bool,
        bit_depth_minus8: u32,
        transfer_characteristics: Option<u32>,
    ) -> Vec<u8> {
        let mut bw = BitWriter::new();
        bw.write_bits(0, 4); // vps_id
        bw.write_bits(max_sub_layers_minus1 as u32, 3);
        bw.write_bit(1); // temporal_id_nesting_flag
        bw.write_bits(0, 2); // general_profile_space
        bw.write_bit(0); // general_tier_flag
        bw.write_bits(profile_idc, 5);
        bw.write_bits(1 << (31 - profile_idc), 32); // profile_compatibility
        bw.write_bits(0, 32); // constraint high
        bw.write_bits(0, 16); // constraint low
        bw.write_bits(120, 8); // general_level_idc
        if max_sub_layers_minus1 > 0 {
            for _ in 0..max_sub_layers_minus1 {
                bw.write_bit(0);
                bw.write_bit(1);
            }
            bw.write_bits(0, (8 - max_sub_layers_minus1) * 2);
            for _ in 0..max_sub_layers_minus1 {
                bw.write_bits(120, 8); // sub_layer_level_idc
            }
        }
        bw.write_ue(0); // sps_id
        bw.write_ue(1); // chroma_format_idc = 4:2:0
        bw.write_ue(1920);
        bw.write_ue(1080);
        if conformance_window {
            bw.write_bit(1);
            bw.write_ue(0);
            bw.write_ue(0);
            bw.write_ue(0);
            bw.write_ue(8);
        } else {
            bw.write_bit(0);
        }
        bw.write_ue(bit_depth_minus8);
        bw.write_ue(bit_depth_minus8);
        if let Some(tc) = transfer_characteristics {
            bw.write_ue(4); // log2_max_pic_order_cnt_lsb_minus4
            bw.write_bit(0); // sps_sub_layer_ordering_info_present_flag
            bw.write_ue(4); // max_dec_pic_buffering_minus1
            bw.write_ue(0); // max_num_reorder_pics
            bw.write_ue(0); // max_latency_increase_plus1
            bw.write_ue(0); // log2_min_luma_cb_size_minus3
            bw.write_ue(3); // log2_diff_max_min_luma_cb_size
            bw.write_ue(0); // log2_min_luma_tb_size_minus2
            bw.write_ue(3); // log2_diff_max_min_luma_tb_size
            bw.write_ue(0); // max_transform_hierarchy_depth_inter
            bw.write_ue(0); // max_transform_hierarchy_depth_intra
            bw.write_bit(0); // scaling_list_enabled_flag
            bw.write_bit(0); // amp_enabled_flag
            bw.write_bit(0); // sao_enabled_flag
            bw.write_bit(0); // pcm_enabled_flag
            bw.write_ue(0); // num_short_term_ref_pic_sets
            bw.write_bit(0); // long_term_ref_pics_present_flag
            bw.write_bit(0); // sps_temporal_mvp_enabled_flag
            bw.write_bit(0); // strong_intra_smoothing_enabled_flag
            bw.write_bit(1); // vui_parameters_present_flag
            bw.write_bit(0); // aspect_ratio_info_present_flag
            bw.write_bit(0); // overscan_info_present_flag
            bw.write_bit(1); // video_signal_type_present_flag
            bw.write_bits(5, 3); // video_format = unspecified
            bw.write_bit(1); // video_full_range_flag
            bw.write_bit(1); // colour_description_present_flag
            bw.write_bits(9, 8); // colour_primaries = BT.2020
            bw.write_bits(tc, 8); // transfer_characteristics
            bw.write_bits(9, 8); // matrix_coeffs = BT.2020nc
        }
        bw.write_bit(1); // trailing bit
        let rbsp = bw.finish();

        // Escape emulation prevention bytes and prepend Annex-B + SPS NAL header.
        let mut out = vec![0, 0, 0, 1, 33 << 1, 1];
        let mut zeros = 0;
        for b in rbsp {
            if zeros >= 2 && b <= 3 {
                out.push(3);
                zeros = 0;
            }
            out.push(b);
            if b == 0 {
                zeros += 1;
            } else {
                zeros = 0;
            }
        }
        out
    }

    fn build_av1_seq_header_obu(
        seq_profile: u32,
        reduced_still: bool,
        with_timing: bool,
        high_bitdepth: bool,
        twelve_bit: bool,
        transfer_characteristics: Option<u32>,
    ) -> Vec<u8> {
        let mut bw = BitWriter::new();
        bw.write_bits(seq_profile, 3);
        bw.write_bit(0); // still_picture
        bw.write_bit(reduced_still as u32);
        if reduced_still {
            bw.write_bits(8, 5); // seq_level_idx[0]
        } else {
            bw.write_bit(with_timing as u32);
            if with_timing {
                bw.write_bits(1, 32); // num_units_in_display_tick
                bw.write_bits(60, 32); // time_scale
                bw.write_bit(0); // equal_picture_interval
                bw.write_bit(0); // decoder_model_info_present_flag
            }
            bw.write_bit(0); // initial_display_delay_present_flag
            bw.write_bits(0, 5); // operating_points_cnt_minus_1
            bw.write_bits(0, 12); // operating_point_idc[0]
            bw.write_bits(8, 5); // seq_level_idx[0] (>7 => tier follows)
            bw.write_bit(0); // seq_tier[0]
        }
        bw.write_bits(10, 4); // frame_width_bits_minus_1 (11 bits)
        bw.write_bits(10, 4); // frame_height_bits_minus_1 (11 bits)
        bw.write_bits(1919, 11);
        bw.write_bits(1079, 11);
        if !reduced_still {
            bw.write_bit(0); // frame_id_numbers_present_flag
        }
        bw.write_bits(0, 3); // sb128, filter_intra, intra_edge
        if !reduced_still {
            bw.write_bits(0, 4); // interintra..dual_filter
            bw.write_bit(1); // enable_order_hint
            bw.write_bits(0, 2); // jnt_comp, ref_frame_mvs
            bw.write_bit(1); // seq_choose_screen_content_tools
            bw.write_bit(1); // seq_choose_integer_mv
            bw.write_bits(6, 3); // order_hint_bits_minus_1
        }
        bw.write_bits(0, 3); // superres, cdef, restoration
        bw.write_bit(high_bitdepth as u32);
        if seq_profile == 2 && high_bitdepth {
            bw.write_bit(twelve_bit as u32);
        }
        if let Some(tc) = transfer_characteristics {
            if seq_profile != 1 {
                bw.write_bit(0); // mono_chrome
            }
            bw.write_bit(1); // color_description_present_flag
            bw.write_bits(9, 8); // color_primaries = BT.2020
            bw.write_bits(tc, 8); // transfer_characteristics
            bw.write_bits(9, 8); // matrix_coefficients = BT.2020nc
        }
        let payload = bw.finish();

        // Prepend a 0-size temporal delimiter OBU, then sequence header OBU with size field.
        let mut out = vec![(2 << 3) | 0x02, 0];
        out.push((1 << 3) | 0x02);
        out.push(payload.len() as u8);
        out.extend_from_slice(&payload);
        out
    }

    #[test]
    fn hevc_bit_depth_and_hdr() {
        let sps_8 = build_hevc_sps_annex_b(1, 0, false, 0, None);
        assert_eq!(
            parse_hevc_stream_info(&sps_8),
            Some(VideoStreamInfo {
                bit_depth: Some(8),
                is_hdr: false,
            })
        );

        let sps_10_sdr = build_hevc_sps_annex_b(2, 0, true, 2, Some(1));
        assert_eq!(
            parse_hevc_stream_info(&sps_10_sdr),
            Some(VideoStreamInfo {
                bit_depth: Some(10),
                is_hdr: false,
            })
        );

        let sps_10_pq = build_hevc_sps_annex_b(2, 2, true, 2, Some(16));
        assert_eq!(
            parse_hevc_stream_info(&sps_10_pq),
            Some(VideoStreamInfo {
                bit_depth: Some(10),
                is_hdr: true,
            })
        );

        let sps_10_hlg = build_hevc_sps_annex_b(2, 0, false, 2, Some(18));
        assert_eq!(
            parse_hevc_stream_info(&sps_10_hlg),
            Some(VideoStreamInfo {
                bit_depth: Some(10),
                is_hdr: true,
            })
        );
    }

    #[test]
    fn hevc_ignores_non_sps_and_truncated() {
        // Non-SPS NAL (type 19 IDR_W_RADL)
        assert_eq!(parse_hevc_stream_info(&[0, 0, 1, 19 << 1, 1, 0x80]), None);
        // Truncated SPS
        assert_eq!(parse_hevc_stream_info(&[0, 0, 1, 33 << 1, 1, 0x01]), None);
    }

    #[test]
    fn av1_bit_depth_and_hdr() {
        let seq_8 = build_av1_seq_header_obu(0, false, false, false, false, None);
        assert_eq!(
            parse_av1_stream_info(&seq_8),
            Some(VideoStreamInfo {
                bit_depth: Some(8),
                is_hdr: false,
            })
        );

        let seq_10_sdr = build_av1_seq_header_obu(0, false, true, true, false, Some(1));
        assert_eq!(
            parse_av1_stream_info(&seq_10_sdr),
            Some(VideoStreamInfo {
                bit_depth: Some(10),
                is_hdr: false,
            })
        );

        let seq_10_pq = build_av1_seq_header_obu(0, true, false, true, false, Some(16));
        assert_eq!(
            parse_av1_stream_info(&seq_10_pq),
            Some(VideoStreamInfo {
                bit_depth: Some(10),
                is_hdr: true,
            })
        );

        let seq_12_hlg = build_av1_seq_header_obu(2, false, false, true, true, Some(18));
        assert_eq!(
            parse_av1_stream_info(&seq_12_hlg),
            Some(VideoStreamInfo {
                bit_depth: Some(12),
                is_hdr: true,
            })
        );
    }

    #[test]
    fn av1_rejects_invalid_and_truncated() {
        // Forbidden bit set
        assert_eq!(parse_av1_stream_info(&[0x88, 0x00]), None);
        // Truncated sequence header
        assert_eq!(parse_av1_stream_info(&[(1 << 3) | 0x02, 1, 0x00]), None);
    }
}
