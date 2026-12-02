<?php
const CRF_BRANDING_DIR = '/boot/config/plugins/ci-runner-farm';
const CRF_BRANDING_LIMIT = 524288;
const CRF_BRANDING_DEFAULT_DESTINATION = '/Compose';

function crf_color_scheme(string $dir = CRF_BRANDING_DIR): string {
    return @file_get_contents("$dir/arcon-color-scheme", false, null, 0, 7) === 'arcon'
        ? 'arcon' : 'unraid';
}

function crf_branding_destination($value): ?string {
    if (!is_string($value) || strlen($value) > 160 ||
        !preg_match('~^/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+/?\z~D', $value)) {
        return null;
    }
    return rtrim($value, '/');
}

function crf_branding_logo_type(string $bytes): ?string {
    if ($bytes === '' || strlen($bytes) > CRF_BRANDING_LIMIT) return null;
    $image = @getimagesizefromstring($bytes);
    if (!$image || $image[0] < 1 || $image[1] < 1 || $image[0] > 2048 || $image[1] > 2048) return null;
    $types = [IMAGETYPE_PNG => 'image/png', IMAGETYPE_JPEG => 'image/jpeg', IMAGETYPE_WEBP => 'image/webp'];
    return $types[$image[2]] ?? null;
}

function crf_branding_state(string $dir = CRF_BRANDING_DIR): array {
    $destination = @file_get_contents("$dir/arcon-logo-destination", false, null, 0, 161);
    $logoFile = "$dir/arcon-logo-upload";
    $hash = is_file($logoFile) ? @hash_file('sha256', $logoFile) : false;
    return [
        'destination' => crf_branding_destination($destination) ?? CRF_BRANDING_DEFAULT_DESTINATION,
        'customLogo' => $hash ? '/plugins/ci-runner-farm/include/arcon-logo.php?v=' . $hash : null,
    ];
}
