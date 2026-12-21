#+build windows
package sys

import "core:c"

foreign import libwebp "../../third_party/libwebp/libwebp.lib"

WEBP_DECODER_ABI_VERSION :: 0x0210
WEBP_DEMUX_ABI_VERSION :: 0x0107

WEBP_ANIMATION_FLAG :: 0x02

WebPCspMode :: enum c.int {
	RGB       = 0,
	RGBA      = 1,
	BGR       = 2,
	BGRA      = 3,
	ARGB      = 4,
	RGBA_4444 = 5,
	RGB_565   = 6,
	rgbA      = 7,
	bgrA      = 8,
	Argb      = 9,
	rgbA_4444 = 10,
	YUV       = 11,
	YUVA      = 12,
}

VP8StatusCode :: enum c.int {
	OK                  = 0,
	OUT_OF_MEMORY       = 1,
	INVALID_PARAM       = 2,
	BITSTREAM_ERROR     = 3,
	UNSUPPORTED_FEATURE = 4,
	SUSPENDED           = 5,
	USER_ABORT          = 6,
	NOT_ENOUGH_DATA     = 7,
}

WebPFormatFeature :: enum c.int {
	FORMAT_FLAGS     = 0,
	CANVAS_WIDTH     = 1,
	CANVAS_HEIGHT    = 2,
	LOOP_COUNT       = 3,
	BACKGROUND_COLOR = 4,
	FRAME_COUNT      = 5,
}

WebPDemuxState :: enum c.int {
	PARSE_ERROR    = -1,
	PARSING_HEADER = 0,
	PARSED_HEADER  = 1,
	DONE           = 2,
}

WebPMuxAnimDispose :: enum c.int {
	NONE       = 0,
	BACKGROUND = 1,
}

WebPMuxAnimBlend :: enum c.int {
	BLEND    = 0,
	NO_BLEND = 1,
}

WebPRGBABuffer :: struct {
	rgba:   [^]u8,
	stride: c.int,
	size:   c.size_t,
}

WebPYUVABuffer :: struct {
	y, u, v, a:                             [^]u8,
	y_stride, u_stride, v_stride, a_stride: c.int,
	y_size, u_size, v_size, a_size:         c.size_t,
}

WebPDecBuffer :: struct {
	colorspace:         WebPCspMode,
	width, height:      c.int,
	is_external_memory: c.int,
	u:                  struct #raw_union {
		RGBA: WebPRGBABuffer,
		YUVA: WebPYUVABuffer,
	},
	pad:                [4]u32,
	private_memory:     [^]u8,
}

WebPBitstreamFeatures :: struct {
	width:         c.int,
	height:        c.int,
	has_alpha:     c.int,
	has_animation: c.int,
	format:        c.int,
	pad:           [5]u32,
}

WebPDecoderOptions :: struct {
	bypass_filtering:         c.int,
	no_fancy_upsampling:      c.int,
	use_cropping:             c.int,
	crop_left, crop_top:      c.int,
	crop_width, crop_height:  c.int,
	use_scaling:              c.int,
	scaled_width:             c.int,
	scaled_height:            c.int,
	use_threads:              c.int,
	dithering_strength:       c.int,
	flip:                     c.int,
	alpha_dithering_strength: c.int,
	pad:                      [5]u32,
}

WebPDecoderConfig :: struct {
	input:   WebPBitstreamFeatures,
	output:  WebPDecBuffer,
	options: WebPDecoderOptions,
}

WebPData :: struct {
	bytes: [^]u8,
	size:  c.size_t,
}

WebPDemuxer :: struct {}

WebPAnimDecoder :: struct {}

WebPIterator :: struct {
	frame_num:          c.int,
	num_frames:         c.int,
	x_offset, y_offset: c.int,
	width, height:      c.int,
	duration:           c.int,
	dispose_method:     WebPMuxAnimDispose,
	complete:           c.int,
	fragment:           WebPData,
	has_alpha:          c.int,
	blend_method:       WebPMuxAnimBlend,
	pad:                [2]u32,
	private_:           rawptr,
}

WebPAnimDecoderOptions :: struct {
	color_mode:  WebPCspMode,
	use_threads: c.int,
	padding:     [7]u32,
}

WebPAnimInfo :: struct {
	canvas_width:  u32,
	canvas_height: u32,
	loop_count:    u32,
	bgcolor:       u32,
	frame_count:   u32,
	pad:           [4]u32,
}

#assert(size_of(WebPDecBuffer) == 120 && offset_of(WebPDecBuffer, u) == 16 && offset_of(WebPDecBuffer, private_memory) == 112)
#assert(size_of(WebPBitstreamFeatures) == 40 && size_of(WebPDecoderOptions) == 76)
#assert(size_of(WebPDecoderConfig) == 240 && offset_of(WebPDecoderConfig, output) == 40 && offset_of(WebPDecoderConfig, options) == 160)
#assert(size_of(WebPIterator) == 80 && offset_of(WebPIterator, fragment) == 40 && offset_of(WebPIterator, has_alpha) == 56 && offset_of(WebPIterator, private_) == 72)
#assert(size_of(WebPAnimDecoderOptions) == 36 && size_of(WebPAnimInfo) == 36 && size_of(WebPData) == 16)

@(default_calling_convention = "c")
foreign libwebp {
	WebPGetFeaturesInternal :: proc(data: [^]u8, data_size: c.size_t, features: ^WebPBitstreamFeatures, version: c.int) -> VP8StatusCode ---
	WebPInitDecoderConfigInternal :: proc(config: ^WebPDecoderConfig, version: c.int) -> c.int ---
	WebPDecode :: proc(data: [^]u8, data_size: c.size_t, config: ^WebPDecoderConfig) -> VP8StatusCode ---
	WebPFreeDecBuffer :: proc(buffer: ^WebPDecBuffer) ---
	WebPDemuxInternal :: proc(data: ^WebPData, allow_partial: c.int, state: ^WebPDemuxState, version: c.int) -> ^WebPDemuxer ---
	WebPDemuxDelete :: proc(demux: ^WebPDemuxer) ---
	WebPDemuxGetI :: proc(demux: ^WebPDemuxer, feature: WebPFormatFeature) -> u32 ---
	WebPDemuxGetFrame :: proc(demux: ^WebPDemuxer, frame_number: c.int, iter: ^WebPIterator) -> c.int ---
	WebPDemuxReleaseIterator :: proc(iter: ^WebPIterator) ---
	WebPAnimDecoderOptionsInitInternal :: proc(options: ^WebPAnimDecoderOptions, version: c.int) -> c.int ---
	WebPAnimDecoderNewInternal :: proc(data: ^WebPData, options: ^WebPAnimDecoderOptions, version: c.int) -> ^WebPAnimDecoder ---
	WebPAnimDecoderGetNext :: proc(decoder: ^WebPAnimDecoder, buffer: ^[^]u8, timestamp: ^c.int) -> c.int ---
	WebPAnimDecoderReset :: proc(decoder: ^WebPAnimDecoder) ---
	WebPAnimDecoderDelete :: proc(decoder: ^WebPAnimDecoder) ---
}

webp_get_features :: proc(data: []u8, features: ^WebPBitstreamFeatures) -> VP8StatusCode {
	return WebPGetFeaturesInternal(raw_data(data), c.size_t(len(data)), features, WEBP_DECODER_ABI_VERSION)
}

webp_init_decoder_config :: proc(config: ^WebPDecoderConfig) -> bool {
	return WebPInitDecoderConfigInternal(config, WEBP_DECODER_ABI_VERSION) != 0
}

webp_demux :: proc(data: []u8) -> ^WebPDemuxer {
	bytes := WebPData{raw_data(data), c.size_t(len(data))}
	return WebPDemuxInternal(&bytes, 0, nil, WEBP_DEMUX_ABI_VERSION)
}

webp_anim_decoder_new :: proc(data: []u8, mode: WebPCspMode) -> ^WebPAnimDecoder {
	options: WebPAnimDecoderOptions
	if WebPAnimDecoderOptionsInitInternal(&options, WEBP_DEMUX_ABI_VERSION) == 0 do return nil
	options.color_mode = mode
	bytes := WebPData{raw_data(data), c.size_t(len(data))}
	return WebPAnimDecoderNewInternal(&bytes, &options, WEBP_DEMUX_ABI_VERSION)
}
