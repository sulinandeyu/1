#!/usr/bin/env python3
"""Render the production-B photographic-master contract on local validation photos.

This is a Windows projection of the production parameter contract.  It uses
the same operator order as PT-LEARN-007, but it is not Apple Core Image proof.
All parameters are derived from current-image pixels and available masks.  The
autumn reference T is loaded only after rendering for evaluation/contact-sheet
output and is never passed to ``analyse`` or ``make_new_contract``.
"""

from __future__ import annotations

import hashlib
import json
import math
import shutil
import sys
from copy import deepcopy
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from PhotographyInverseSolver.cross_platform_oracle_contract import (
    HUE_CENTERS,
    render,
    rgb_to_hsl,
)


SOURCE_ROOT = ROOT / "output" / "adobe_workflow_automation" / "20261127"
MASK_ROOT = ROOT / "output" / "visual_photography_director_v1" / "01_scene_understanding"
BLIND_ROOT = ROOT / "output" / "auto_enhancement_benchmark_v1" / "blind_assets"
OUTPUT_ROOT = ROOT / "output" / "pt_independent_solver_004_20261204"
SCENES = {
    "autumn_street": {
        "source": SOURCE_ROOT / "autumn_street" / "A_source_exact_copy.jpg",
        "target": SOURCE_ROOT / "autumn_street" / "T_reference_exact_copy.jpg",
        "mask_folder": MASK_ROOT / "autumn_street",
    },
    "indoor_mixed_light": {
        "source": SOURCE_ROOT / "indoor_mixed_light" / "A_source_exact_copy.jpg",
        "target": None,
        "mask_folder": None,
    },
    "day_building": {
        "source": SOURCE_ROOT / "day_building" / "A_source_exact_copy.jpg",
        "target": None,
        "mask_folder": None,
    },
    "overcast_trees": {
        "source": SOURCE_ROOT / "overcast_trees" / "A_source_exact_copy.jpg",
        "target": None,
        "mask_folder": None,
    },
    # Held-out from the four scenes used while correcting the objective.  The
    # same A-only contract runs unchanged; the name is output bookkeeping, not
    # a solver input or a scene preset.
    "persimmon_courtyard_holdout": {
        "source": BLIND_ROOT / "persimmon_courtyard" / "original.png",
        "target": None,
        "mask_folder": None,
    },
}
ANCHORS = np.array([0.0, 0.08, 0.22, 0.50, 0.72, 0.90, 1.0], np.float32)


def clamp(value: float, low: float, high: float) -> float:
    return float(min(high, max(low, value)))


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def load_rgb(path: Path) -> np.ndarray:
    with Image.open(path) as image:
        return np.asarray(image.convert("RGB"), np.float32) / 255.0


def analyse(encoded: np.ndarray) -> dict:
    height, width = encoded.shape[:2]
    step = max(1, int(math.sqrt(height * width / 900_000)))
    sample = encoded[::step, ::step]
    luma = sample @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    hue, saturation, lightness = rgb_to_hsl(sample)
    hue_distance = np.minimum(
        np.abs(hue[..., None] - HUE_CENTERS),
        1 - np.abs(hue[..., None] - HUE_CENTERS),
    )
    chromatic = saturation > 0.10
    ratios = []
    for index in range(8):
        membership = chromatic & (hue_distance[..., index] < 0.075)
        ratios.append(float(np.mean(membership)))
    neutral = saturation < 0.10
    neutral_rgb = sample[neutral].mean(axis=0) if np.any(neutral) else sample.mean(axis=(0, 1))
    p = np.quantile(luma, [0.01, 0.05, 0.10, 0.50, 0.90, 0.95, 0.99])
    tonal_color = []
    for zone_name, zone_mask in (
        ("shadows", luma < 0.30),
        ("midtones", (luma >= 0.30) & (luma < 0.72)),
        ("highlights", luma >= 0.72),
    ):
        zone_count = max(1, int(np.count_nonzero(zone_mask)))
        zone_neutral = zone_mask & (saturation <= 0.075) & (luma >= 0.12) & (luma <= 0.92)
        neutral_count = int(np.count_nonzero(zone_neutral))
        zone_rgb = sample[zone_neutral].mean(axis=0) if neutral_count else np.zeros(3, np.float32)
        zone_hues = [float(np.mean(zone_mask & chromatic & (hue_distance[..., index] < 0.075))) for index in range(8)]
        neutral_coverage = neutral_count / zone_count
        tonal_color.append({
            "name": zone_name,
            "pixel_coverage": float(np.mean(zone_mask)),
            "average_luminance": float(luma[zone_mask].mean()) if np.any(zone_mask) else 0.0,
            "average_saturation": float(saturation[zone_mask].mean()) if np.any(zone_mask) else 0.0,
            "hue_ratios": zone_hues,
            "neutral_coverage": neutral_coverage,
            "neutral_warm_bias": float(zone_rgb[0] - zone_rgb[2]),
            "neutral_green_bias": float(zone_rgb[1] - (zone_rgb[0] + zone_rgb[2]) * 0.5),
            "neutral_confidence": clamp(neutral_coverage / 0.08, 0.0, 1.0),
        })
    three_by_three = []
    for row in range(3):
        for column in range(3):
            ys = slice(row * sample.shape[0] // 3, (row + 1) * sample.shape[0] // 3)
            xs = slice(column * sample.shape[1] // 3, (column + 1) * sample.shape[1] // 3)
            zone = sample[ys, xs]
            three_by_three.append([
                float(np.mean(zone[..., 0] - zone[..., 2])),
                float(np.mean(zone[..., 1] - (zone[..., 0] + zone[..., 2]) * 0.5)),
            ])
    spatial_color_variance = float(np.sqrt(np.var(np.asarray(three_by_three), axis=0).sum()))
    ranked_hues = np.argsort(np.asarray(ratios))[::-1]
    return {
        "width": width,
        "height": height,
        "average_luminance": float(luma.mean()),
        "average_saturation": float(saturation.mean()),
        "luminance_quantiles": [float(value) for value in p],
        "contrast_p90_p10": float(p[4] - p[2]),
        "shadow_ratio": float(np.mean(luma < 0.16)),
        "highlight_ratio": float(np.mean(luma > 0.82)),
        "black_ratio": float(np.mean(luma < 0.025)),
        "white_ratio": float(np.mean(luma > 0.975)),
        "neutral_coverage": float(np.mean(neutral)),
        "neutral_rgb": [float(value) for value in neutral_rgb],
        "hue_ratios": ratios,
        "tonal_color_zones": tonal_color,
        "primary_hue_index": int(ranked_hues[0]) if sum(ratios) > 0 else None,
        "secondary_hue_index": int(ranked_hues[1]) if sum(ratios) > 0 else None,
        "palette_separation": float(ratios[int(ranked_hues[1])] / max(1e-6, sum(ratios))),
        "spatial_color_variance": spatial_color_variance,
    }


def smooth_membership(distance: np.ndarray, width: float) -> np.ndarray:
    value = np.clip(1 - distance / width, 0, 1)
    return (value * value * (3 - 2 * value)).astype(np.float32)


def generated_masks(encoded: np.ndarray) -> dict[str, np.ndarray]:
    hue, saturation, lightness = rgb_to_hsl(encoded)
    distance = np.minimum(np.abs(hue[..., None] - HUE_CENTERS), 1 - np.abs(hue[..., None] - HUE_CENTERS))
    chroma_guard = np.clip((saturation - 0.055) / 0.18, 0, 1).astype(np.float32)
    warm = np.maximum(
        smooth_membership(distance[..., 1], 0.11),
        smooth_membership(distance[..., 2], 0.105),
    ) * chroma_guard
    green = smooth_membership(distance[..., 3], 0.14) * chroma_guard
    highlight = np.clip((lightness - 0.68) / 0.24, 0, 1).astype(np.float32)
    shadow = np.clip((0.30 - lightness) / 0.24, 0, 1).astype(np.float32)
    return {"warm": warm, "green": green, "highlight": highlight, "shadow": shadow}


def load_semantic_masks(folder: Path | None, size: tuple[int, int]) -> dict[str, np.ndarray]:
    if folder is None:
        return {}
    masks = {}
    for region in ("ground", "vegetation", "sky", "architecture"):
        path = folder / f"mask_{region}.png"
        if not path.exists():
            continue
        with Image.open(path) as mask_image:
            resized = mask_image.convert("L").resize(size, Image.Resampling.BILINEAR)
            masks[region] = np.asarray(resized, np.float32) / 255.0
    return masks


def mask_statistics(encoded: np.ndarray, masks: dict[str, np.ndarray]) -> dict:
    luma = encoded @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    _, saturation, _ = rgb_to_hsl(encoded)
    result = {}
    for name, mask in masks.items():
        weight = np.clip(mask, 0, 1)
        total = float(weight.sum())
        if total < 1:
            continue
        result[name] = {
            "coverage": float(np.mean(weight > 0.25)),
            "average_luminance": float((luma * weight).sum() / total),
            "average_saturation": float((saturation * weight).sum() / total),
        }
    return result


def identity_contract() -> dict:
    return {
        "exposure_ev": 0.0,
        "master_curve": ANCHORS.tolist(),
        "rgb_curves": np.repeat(ANCHORS[None, :], 3, axis=0).tolist(),
        "rgb_intensity": 0.0,
        "hsl": np.zeros((8, 3), np.float32).tolist(),
        "tonal_grade": np.zeros((3, 3), np.float32).tolist(),
        "regional": [],
    }


def make_old_contract(measurement: dict) -> dict:
    p = identity_contract()
    delta = clamp(0.50 - measurement["average_luminance"], -0.08, 0.08)
    p["exposure_ev"] = delta * 0.18
    color_headroom = max(0.0, 0.31 - measurement["average_saturation"])
    # The old production fallback's global vibrance is represented as weak,
    # hue-preserving saturation adjustments in the eight supported ranges.
    weak_saturation = clamp(color_headroom * 0.025, 0.0, 0.008)
    p["hsl"] = [[0.0, weak_saturation, 0.0] for _ in range(8)]
    return p


def make_new_contract(measurement: dict, regions: dict) -> tuple[dict, dict]:
    p = identity_contract()
    average = measurement["average_luminance"]
    contrast = measurement["contrast_p90_p10"]
    shadow_ratio = measurement["shadow_ratio"]
    highlight_ratio = measurement["highlight_ratio"]
    neutral_coverage = measurement["neutral_coverage"]
    hue_ratios = measurement["hue_ratios"]

    target_average = average
    if average > 0.56:
        target_average -= clamp((average - 0.56) * 0.45, 0.0, 0.055)
    elif average < 0.39:
        target_average += clamp((0.39 - average) * 0.38, 0.0, 0.050)
    p["exposure_ev"] = clamp(math.log2((target_average + 1e-4) / (average + 1e-4)), -0.16, 0.14)

    # PT-AUTOCOLOR-001: a technically normal exposure still receives a measured
    # photographic tone shape. Depth comes from percentile spread, endpoint
    # occupancy, neutral material coverage and noise-safe midtone headroom;
    # it is not selected by the scene name.
    depth = clamp(
        0.30
        + max(0, 0.66 - contrast) * 1.05
        + shadow_ratio * 0.38
        + highlight_ratio * 0.26
        + neutral_coverage * 0.16
        + max(0, average - 0.50) * 0.72,
        0.30,
        1.0,
    )
    shadow_protection = clamp((shadow_ratio - 0.18) / 0.25, 0.0, 1.0)
    highlight_pressure = clamp(highlight_ratio / 0.20, 0.0, 1.0)
    p["master_curve"] = [
        0.0,
        clamp(0.08 - depth * 0.014 + shadow_protection * 0.012, 0.058, 0.095),
        clamp(0.22 - depth * 0.043 + shadow_protection * 0.020, 0.175, 0.235),
        clamp(0.50 - depth * 0.030 + shadow_protection * 0.012, 0.465, 0.51),
        clamp(0.72 + depth * 0.034 - highlight_pressure * 0.014, 0.71, 0.762),
        clamp(0.90 - highlight_pressure * 0.048, 0.845, 0.90),
        1.0,
    ]

    neutral_rgb = np.array(measurement["neutral_rgb"], np.float32)
    neutral_bias = neutral_rgb - float(neutral_rgb.mean())
    correction = np.clip(-neutral_bias * 0.42, -0.025, 0.025)
    curves = np.repeat(ANCHORS[None, :], 3, axis=0)
    for channel in range(3):
        curves[channel, 1:6] += correction[channel] * np.array([0.55, 0.85, 1.0, 0.75, 0.35], np.float32)
    p["rgb_curves"] = np.clip(curves, 0, 1).tolist()
    p["rgb_intensity"] = clamp(0.38 + float(np.max(np.abs(correction))) * 10, 0.38, 0.60)

    hsl = np.zeros((8, 3), np.float32)
    red, orange, yellow, green, cyan, blue, purple, magenta = hue_ratios
    chroma_confidence = clamp(measurement["average_saturation"] / 0.20, 0.18, 1.0)
    warm_coverage = orange + yellow
    warm_selectivity = clamp(1.0 - max(0.0, warm_coverage - 0.38) / 0.55, 0.12, 1.0)
    warm_presence = (
        clamp(warm_coverage / 0.22, 0.0, 1.0)
        * chroma_confidence
        * warm_selectivity
    )
    green_presence = clamp(green / 0.24, 0.0, 1.0)
    cool_presence = clamp((cyan + blue) / 0.20, 0.0, 1.0)
    hsl[1] = [-0.008 * warm_presence, 0.14 * warm_presence, 0.012 * warm_presence]
    hsl[2] = [-0.015 * warm_presence, 0.19 * warm_presence, 0.026 * warm_presence]
    hsl[3] = [-0.010 * green_presence, -0.085 * green_presence, -0.020 * green_presence]
    hsl[4] = [0.005 * cool_presence, -0.070 * cool_presence, -0.014 * cool_presence]
    hsl[5] = [0.004 * cool_presence, -0.085 * cool_presence, -0.020 * cool_presence]
    hsl[0, 1] = 0.025 * clamp(red / 0.10, 0.0, 1.0)
    hsl[6, 1] = -0.035 * clamp(purple / 0.06, 0.0, 1.0)
    hsl[7, 1] = -0.035 * clamp(magenta / 0.06, 0.0, 1.0)
    p["hsl"] = hsl.tolist()

    colour_relationship = clamp(neutral_coverage * 1.4 + warm_presence * 0.30, 0.0, 1.0)
    cool_amount = 0.012 + colour_relationship * 0.019
    warm_amount = warm_presence * 0.018
    p["tonal_grade"] = [
        [-cool_amount * 0.70, 0.0, cool_amount],
        [-cool_amount * 0.22, 0.0, cool_amount * 0.32],
        [warm_amount, warm_amount * 0.28, -warm_amount * 0.72],
    ]

    regional = []
    ground = regions.get("ground")
    vegetation = regions.get("vegetation")
    if ground and vegetation and ground["coverage"] >= 0.04 and vegetation["coverage"] >= 0.04:
        dominance = ground["average_luminance"] - vegetation["average_luminance"]
        colour_advantage = vegetation["average_saturation"] - ground["average_saturation"]
        evidence = clamp(dominance / 0.24, 0.0, 1.0) * 0.48 + clamp(colour_advantage / 0.24, 0.0, 1.0) * 0.52
        if evidence >= 0.18:
            regional.append({
                "region": "ground",
                "exposure_ev": -clamp(0.16 + evidence * 0.34, 0.16, 0.50),
                "contrast": 1.0 + evidence * 0.07,
                "saturation": 1.0 - evidence * 0.055,
            })
            regional.append({
                "region": "vegetation",
                "exposure_ev": clamp(max(0.0, average - vegetation["average_luminance"]) * 0.28, 0.0, 0.09),
                "contrast": 1.0 + evidence * 0.025,
                "saturation": 1.0 + warm_presence * 0.065,
            })
    if regions.get("sky", {}).get("coverage", 0) >= 0.035 and highlight_ratio > 0.06:
        regional.append({
            "region": "sky",
            "exposure_ev": -clamp(highlight_ratio * 0.32, 0.02, 0.09),
            "contrast": 0.99,
            "saturation": 1.0 - cool_presence * 0.04,
        })
    if warm_presence >= 0.18:
        regional.append({
            "region": "warm",
            "exposure_ev": 0.018 + warm_presence * 0.020,
            "contrast": 1.015,
            "saturation": 1.025 + warm_presence * 0.025,
        })
    if highlight_ratio > 0.10 and not any(item["region"] == "sky" for item in regional):
        regional.append({
            "region": "highlight",
            "exposure_ev": -clamp(highlight_ratio * 0.22, 0.02, 0.07),
            "contrast": 0.99,
            "saturation": 0.99,
        })
    p["regional"] = regional
    evidence = {
        "tone_depth": depth,
        "shadow_protection": shadow_protection,
        "highlight_pressure": highlight_pressure,
        "warm_presence": warm_presence,
        "warm_coverage": warm_coverage,
        "warm_selectivity": warm_selectivity,
        "green_presence": green_presence,
        "cool_presence": cool_presence,
        "colour_relationship": colour_relationship,
        "semantic_hierarchy_executed": any(item["region"] == "ground" for item in regional),
    }
    return p, evidence


def make_target_exploration_contracts(
    measurement: dict,
    regions: dict,
) -> tuple[dict, dict[str, dict], dict[str, dict]]:
    """Build three independent A-only targets from the same measured pixels.

    The original ``make_new_contract`` is retained as CURRENT B evidence.  Each
    candidate below changes a different photographic relationship instead of
    multiplying one look's strength.  This is a Windows contract projection,
    not an Apple Core Image claim.
    """
    current, shared = make_new_contract(measurement, regions)
    average = measurement["average_luminance"]
    p01, p05, p10, p50, p90, p95, p99 = measurement["luminance_quantiles"]
    spread = measurement["contrast_p90_p10"]
    noise_proxy = clamp(measurement["black_ratio"] * 2.2 + measurement["shadow_ratio"] * 0.18, 0, 0.38)
    noise_headroom = clamp(1 - noise_proxy * 1.8, 0.32, 1)
    shadow_headroom = clamp((p10 - 0.025) / 0.19, 0, 1)
    highlight_headroom = clamp((0.985 - p90) / 0.30, 0, 1)
    spatial_evidence = clamp(abs(p50 - average) * 2.0 + max(0, spread - 0.34) * 0.75, 0, 1)

    hue = measurement["hue_ratios"]
    red, orange, yellow, green, cyan, blue, purple, magenta = hue
    warm = red * 0.35 + orange + yellow
    cool = cyan + blue + purple * 0.35
    warm_cool = clamp(warm - cool, -0.55, 0.55)
    green_magenta = clamp(green - magenta - purple * 0.35, -0.45, 0.45)
    chromatic = clamp(sum(hue), 0, 0.85)
    color_evidence = clamp(
        abs(warm_cool) * 1.15 + abs(green_magenta) * 0.55 + chromatic * 0.30,
        0,
        1,
    )
    # PT-PARAMETER-FREEDOM-001 mirrors the production contract's full colour
    # vector domain. The previous Windows probe capped channel directions near
    # +/-0.065, which made every candidate look like a weak correction even
    # when the measured palette relationship was strong.
    shadow_vector = np.array(
        [
            clamp(-warm_cool + green_magenta * 0.16, -1.0, 1.0),
            clamp(-green_magenta, -1.0, 1.0),
            clamp(warm_cool + green_magenta * 0.14, -1.0, 1.0),
        ],
        np.float32,
    )
    highlight_vector = np.array(
        [
            clamp(warm_cool - green_magenta * 0.12, -1.0, 1.0),
            clamp(green_magenta, -1.0, 1.0),
            clamp(-warm_cool - green_magenta * 0.10, -1.0, 1.0),
        ],
        np.float32,
    )

    tonal = deepcopy(current)
    tonal_depth = clamp(
        (0.045 + max(0, p50 - 0.40) * 0.16 + spatial_evidence * 0.055 + shadow_headroom * 0.035)
        * noise_headroom,
        0.0,
        1.0,
    )
    tonal["exposure_ev"] = clamp(
        math.log2(max(0.02, average - tonal_depth * 0.48) / max(0.02, average)),
        -10.0,
        10.0,
    )
    tonal["master_curve"] = [
        0.0,
        clamp(0.08 - tonal_depth * 0.17 + (1 - shadow_headroom) * 0.012, 0.055, 0.095),
        clamp(0.22 - tonal_depth * 0.40 + (1 - shadow_headroom) * 0.020, 0.155, 0.235),
        clamp(0.50 - tonal_depth * 0.28, 0.455, 0.505),
        clamp(0.72 + tonal_depth * 0.26, 0.71, 0.765),
        clamp(0.90 - (1 - highlight_headroom) * 0.060, 0.835, 0.90),
        1.0,
    ]
    tonal["hsl"] = (np.asarray(current["hsl"], np.float32) * 0.32).tolist()
    tonal["tonal_grade"] = (np.asarray(current["tonal_grade"], np.float32) * 0.28).tolist()
    for adjustment in tonal["regional"]:
        adjustment["saturation"] = 1 + (adjustment["saturation"] - 1) * 0.30

    color = deepcopy(current)
    color["exposure_ev"] *= 0.35
    color["master_curve"] = (
        ANCHORS + (np.asarray(current["master_curve"], np.float32) - ANCHORS) * 0.48
    ).tolist()
    curve_share = 0.45
    grade_share = 1.0 - curve_share
    shadow_target = shadow_vector * color_evidence
    midtone_target = shadow_vector * 0.62 * color_evidence * 0.68
    highlight_target = highlight_vector * color_evidence * highlight_headroom
    shadow_grade = shadow_target * grade_share
    midtone_grade = midtone_target * grade_share
    highlight_grade = highlight_target * grade_share
    color["tonal_grade"] = [
        shadow_grade.tolist(),
        midtone_grade.tolist(),
        highlight_grade.tolist(),
    ]
    color["rgb_curves"] = np.asarray(color["rgb_curves"], np.float32).tolist()
    dynamic_curves = np.repeat(ANCHORS[None, :], 3, axis=0)
    for channel in range(3):
        shadow = shadow_target[channel] * curve_share
        midtone = midtone_target[channel] * curve_share
        highlight = highlight_target[channel] * curve_share
        dynamic_curves[channel, 1] += shadow
        dynamic_curves[channel, 2] += shadow * 0.13 + midtone * 0.08
        dynamic_curves[channel, 3] += midtone
        dynamic_curves[channel, 4] += midtone * 0.06 + highlight * 0.09
        dynamic_curves[channel, 5] += highlight
    color["rgb_curves"] = np.clip(dynamic_curves, 0, 1).tolist()
    color["rgb_intensity"] = 1.0 if color_evidence > 0.0001 else 0.0
    hsl = np.asarray(color["hsl"], np.float32)
    for index, coverage in enumerate(hue):
        accent = clamp((coverage - 0.018) / 0.15, 0, 1)
        dominance = clamp((coverage - 0.28) / 0.38, 0, 1)
        hsl[index, 1] += clamp(accent * color_evidence * 0.42 - dominance * color_evidence * 0.76, -0.12, 0.10)
    color["hsl"] = np.clip(hsl, [-0.08, -0.35, -0.16], [0.08, 0.35, 0.16]).tolist()
    for adjustment in color["regional"]:
        adjustment["exposure_ev"] *= 0.35
        adjustment["contrast"] = 1 + (adjustment["contrast"] - 1) * 0.35

    spatial = deepcopy(current)
    hierarchy_depth = clamp((0.045 + spatial_evidence * 0.085 + shadow_headroom * 0.055) * noise_headroom, 0.0, 1.0)
    measured_floor = clamp(p05 + noise_proxy * 0.12, 0.0, 1.0)
    ground = regions.get("ground")
    vegetation = regions.get("vegetation")
    has_semantic_hierarchy = bool(
        (ground and ground["coverage"] >= 0.04)
        or (vegetation and vegetation["coverage"] >= 0.04)
    )
    recoverable_shadow = max(0.0, measurement["shadow_ratio"] - measurement["black_ratio"])
    recoverable_highlight = max(0.0, measurement["highlight_ratio"] - measurement["white_ratio"])
    range_opening = clamp(max(0.0, recoverable_shadow - 0.055) * 0.58 * noise_headroom, 0.0, 1.0)
    range_highlight = clamp(max(0.0, recoverable_highlight - 0.035) * 0.42, 0.0, 1.0)
    spatial_target_average = (
        average - hierarchy_depth * 0.24
        if has_semantic_hierarchy
        else average + range_opening * 0.18
    )
    spatial["exposure_ev"] = clamp(
        math.log2(max(0.02, spatial_target_average) / max(0.02, average)),
        -10.0,
        10.0,
    )
    if has_semantic_hierarchy:
        spatial["master_curve"] = (
            ANCHORS + (np.asarray(current["master_curve"], np.float32) - ANCHORS) * 0.70
        ).tolist()
    else:
        # Range/spatial fallback: open recoverable dark values while holding
        # bright fixtures. This is a real luminance-range operation, not a
        # fabricated semantic region.
        spatial["master_curve"] = [
            0.0,
            clamp(0.08 + range_opening * 0.16, 0.08, 0.10),
            clamp(0.22 + range_opening * 0.30, 0.22, 0.255),
            clamp(0.50 + range_opening * 0.15, 0.50, 0.518),
            clamp(0.72 - range_highlight * 0.10, 0.71, 0.72),
            clamp(0.90 - range_highlight * 0.22, 0.878, 0.90),
            1.0,
        ]
    spatial["hsl"] = (np.asarray(current["hsl"], np.float32) * 0.58).tolist()
    spatial["tonal_grade"] = (np.asarray(current["tonal_grade"], np.float32) * 0.62).tolist()
    rebuilt_regions = []
    if ground and ground["coverage"] >= 0.04:
        target_ground = clamp(ground["average_luminance"] - hierarchy_depth, measured_floor, 1.0)
        ev = clamp(math.log2(max(0.02, target_ground) / max(0.02, ground["average_luminance"])), -10.0, 10.0)
        rebuilt_regions.append({"region": "ground", "exposure_ev": ev, "contrast": 1.04 + spatial_evidence * 0.06, "saturation": 0.96})
    if vegetation and vegetation["coverage"] >= 0.04:
        color_lift = max(0, vegetation["average_saturation"] - (ground or {}).get("average_saturation", measurement["average_saturation"]))
        target_vegetation = clamp(vegetation["average_luminance"] + color_lift * 0.055, measured_floor, 1.0)
        ev = clamp(math.log2(max(0.02, target_vegetation) / max(0.02, vegetation["average_luminance"])), -10.0, 10.0)
        rebuilt_regions.append({"region": "vegetation", "exposure_ev": ev, "contrast": 1.025 + spatial_evidence * 0.035, "saturation": 1.0 + shared["warm_presence"] * 0.045})
    for adjustment in current["regional"]:
        if adjustment["region"] not in {"ground", "vegetation"}:
            rebuilt_regions.append(deepcopy(adjustment))
    if not has_semantic_hierarchy:
        if range_opening >= 0.012:
            rebuilt_regions.append({
                "region": "shadow",
                "exposure_ev": clamp(range_opening * 1.15, 0.02, 0.14),
                "contrast": 1.0 + range_opening * 0.20,
                "saturation": 0.985,
            })
        if range_highlight >= 0.008 and not any(item["region"] == "highlight" for item in rebuilt_regions):
            rebuilt_regions.append({
                "region": "highlight",
                "exposure_ev": -clamp(range_highlight * 0.9, 0.015, 0.09),
                "contrast": 0.99,
                "saturation": 0.99,
            })
    spatial["regional"] = rebuilt_regions

    contracts = {
        "tonal_architecture": tonal,
        "color_relationship": color,
        "spatial_hierarchy": spatial,
    }
    evidence = {
        "tonal_architecture": {
            "objective": "black/midtone/highlight architecture",
            "tonal_depth": tonal_depth,
            "shadow_headroom": shadow_headroom,
            "highlight_headroom": highlight_headroom,
        },
        "color_relationship": {
            "objective": "measured hue hierarchy and per-image tonal colour vectors",
            "warm_cool_balance": warm_cool,
            "green_magenta_balance": green_magenta,
            "color_direction_evidence": color_evidence,
            "shadow_vector": shadow_vector.tolist(),
            "highlight_vector": highlight_vector.tolist(),
        },
        "spatial_hierarchy": {
            "objective": "mask-backed hierarchy or declared range/spatial fallback",
            "hierarchy_depth": hierarchy_depth,
            "measured_regional_floor": measured_floor,
            "range_opening_demand": range_opening,
            "range_highlight_demand": range_highlight,
            "semantic_regions_executed": [item["region"] for item in rebuilt_regions if item["region"] in {"ground", "vegetation"}],
            "range_regions_executed": [item["region"] for item in rebuilt_regions if item["region"] in {"shadow", "highlight"}],
        },
    }
    return current, contracts, evidence


def make_joint_autophotography_contracts(
    measurement: dict,
    regions: dict,
) -> tuple[dict, dict[str, dict], dict[str, dict]]:
    """PT-AUTOPHOTOGRAPHY-003 Windows projection of joint production targets.

    Object hue coverage only controls HSL palette density. Tonal RGB vectors are
    derived exclusively from low-chroma evidence inside each luminance zone.
    This mirrors the Swift data contract but remains non-Apple evidence.
    """
    p01, p05, p10, p50, p90, p95, p99 = measurement["luminance_quantiles"]
    average = measurement["average_luminance"]
    spread = measurement["contrast_p90_p10"]
    noise_proxy = clamp(measurement["black_ratio"] * 2.2 + measurement["shadow_ratio"] * 0.18, 0, 0.38)
    noise_headroom = clamp(1 - noise_proxy * 1.8, 0.32, 1)
    shadow_headroom = clamp((p10 - 0.025) / 0.19, 0, 1)
    highlight_demand = clamp(max(0, p95 - 0.82) * 1.4 + measurement["highlight_ratio"] * 0.55, 0, 1)
    spatial_evidence = clamp(abs(p50 - average) * 2 + max(0, spread - 0.34) * 0.75, 0, 1)
    structural_demand = (
        max(0, p50 - 0.38) * 0.52
        + max(0, 0.64 - spread) * 0.34
        + spatial_evidence * 0.22
        + shadow_headroom * 0.12
    ) * noise_headroom
    range_opening = clamp(
        max(0, measurement["shadow_ratio"] - measurement["black_ratio"] - 0.05)
        * 1.6 * noise_headroom,
        0,
        1,
    )
    palette_evidence = clamp(
        measurement["palette_separation"] * 1.45
        + measurement["spatial_color_variance"] * 2.2
        + sum(measurement["hue_ratios"]) * 0.22,
        0,
        1,
    )

    reliable_zones = [
        zone for zone in measurement["tonal_color_zones"]
        if zone["neutral_coverage"] >= 0.012 and zone["neutral_confidence"] >= 0.48
    ]
    reliable_weight = sum(zone["neutral_coverage"] for zone in reliable_zones)
    global_warm = sum(zone["neutral_warm_bias"] * zone["neutral_coverage"] for zone in reliable_zones) / max(1e-6, reliable_weight)
    global_green = sum(zone["neutral_green_bias"] * zone["neutral_coverage"] for zone in reliable_zones) / max(1e-6, reliable_weight)

    def cast_vector(zone: dict) -> tuple[np.ndarray, float]:
        if zone["neutral_coverage"] < 0.012 or zone["neutral_confidence"] < 0.48:
            return np.zeros(3, np.float32), 0.0
        if len(reliable_zones) < 2:
            return np.zeros(3, np.float32), 0.0
        warm = zone["neutral_warm_bias"] - global_warm
        green = zone["neutral_green_bias"] - global_green
        magnitude = math.sqrt(warm * warm + green * green)
        if magnitude <= 0.012:
            return np.zeros(3, np.float32), 0.0
        direction = np.asarray([-warm, -green, warm], np.float32) / max(0.012, magnitude)
        return np.clip(direction, -1, 1), clamp(magnitude / 0.09 * zone["neutral_confidence"], 0, 1)

    # Aggregate luminance zones may contain different materials (for example
    # bright sky versus midtone foliage). Their colour difference is diagnostic
    # only and cannot drive RGB/three-way grading without same-material or
    # reliable local-illumination evidence. Global cast belongs to WB.
    zone_vectors = [(np.zeros(3, np.float32), 0.0) for _ in measurement["tonal_color_zones"]]
    hue = measurement["hue_ratios"]
    primary = measurement["primary_hue_index"]
    secondary = measurement["secondary_hue_index"]
    semantic_coverage = sum(value["coverage"] for key, value in regions.items() if key in {"ground", "vegetation", "sky", "architecture"})

    def contract(depth_scale: float, color_scale: float, spatial_scale: float, shadow_open_scale: float) -> dict:
        p = identity_contract()
        target_average = clamp(
            average - structural_demand * depth_scale * 0.34
            + range_opening * shadow_open_scale * 0.12,
            0.02,
            0.98,
        )
        p["exposure_ev"] = clamp(math.log2(target_average / max(0.02, average)), -10, 10)
        depth = structural_demand * depth_scale
        p["master_curve"] = [
            0.0,
            clamp(0.08 - depth * 0.12 + range_opening * shadow_open_scale * 0.08, 0, 1),
            clamp(0.22 - depth * 0.30 + range_opening * shadow_open_scale * 0.16, 0, 1),
            clamp(0.50 - depth * 0.22 + range_opening * shadow_open_scale * 0.08, 0, 1),
            clamp(0.72 + depth * 0.20 - highlight_demand * 0.05, 0, 1),
            clamp(0.90 - highlight_demand * 0.09, 0, 1),
            1.0,
        ]
        curve_share = 0.45
        grade_share = 0.55
        curves = np.repeat(ANCHORS[None, :], 3, axis=0)
        grades = []
        for zone_index, (direction, amount) in enumerate(zone_vectors):
            amount *= color_scale
            grades.append((direction * amount * grade_share).tolist())
            anchor = (1, 3, 5)[zone_index]
            curves[:, anchor] += direction * amount * curve_share
        p["rgb_curves"] = np.clip(curves, 0, 1).tolist()
        p["rgb_intensity"] = 1.0 if any(amount > 0 for _, amount in zone_vectors) else 0.0
        p["tonal_grade"] = grades
        hsl = np.zeros((8, 3), np.float32)
        chromatic = max(0.01, sum(hue))
        saturation_headroom = max(0, 0.48 - measurement["average_saturation"]) / 0.48
        for index, coverage in enumerate(hue):
            if coverage < 0.012:
                continue
            role = 1.0 if index == secondary else (0.55 if index == primary else 0.28)
            hsl[index, 1] = palette_evidence * color_scale * clamp(coverage / chromatic, 0, 1) * role * saturation_headroom
        p["hsl"] = hsl.tolist()
        floor = max(0.012, p01 + noise_proxy * 0.08)
        regional = []
        ground = regions.get("ground")
        vegetation = regions.get("vegetation")
        if ground and ground["coverage"] >= 0.04:
            target = clamp(ground["average_luminance"] - structural_demand * spatial_scale, floor, 1)
            regional.append({"region": "ground", "exposure_ev": math.log2(max(0.02, target) / max(0.02, ground["average_luminance"])), "contrast": 1 + structural_demand * spatial_scale * 0.45, "saturation": 1.0})
        if vegetation and vegetation["coverage"] >= 0.04:
            lift = max(0, vegetation["average_saturation"] - measurement["average_saturation"]) * palette_evidence * 0.16
            target = clamp(vegetation["average_luminance"] + lift - structural_demand * spatial_scale * 0.18, floor, 1)
            regional.append({"region": "vegetation", "exposure_ev": math.log2(max(0.02, target) / max(0.02, vegetation["average_luminance"])), "contrast": 1 + structural_demand * spatial_scale * 0.28, "saturation": 1 + palette_evidence * color_scale * 0.12})
        if not regional and range_opening > 0.01:
            regional.append({"region": "shadow", "exposure_ev": range_opening * shadow_open_scale, "contrast": 1 + spatial_evidence * spatial_scale * 0.15, "saturation": 1.0})
        if highlight_demand > 0.01:
            regional.append({"region": "highlight", "exposure_ev": -highlight_demand * 0.32, "contrast": 1 - highlight_demand * 0.08, "saturation": 1.0})
        p["regional"] = regional
        return p

    contracts = {
        "joint_balanced": contract(0.82, 0.82, 0.72, 0.82),
        "joint_depth": contract(1.18, 0.78, 1.12, 0.62),
        "joint_open_hierarchy": contract(0.72, 1.08, 1.02, 1.20),
    }
    evidence = {
        key: {
            "objective": "joint tone + palette + tonal-zone cast + spatial hierarchy",
            "structural_demand": structural_demand,
            "palette_evidence": palette_evidence,
            "zone_cast_vectors": [
                {"direction": direction.tolist(), "amount": amount}
                for direction, amount in zone_vectors
            ],
            "semantic_coverage": semantic_coverage,
            "uses_object_hue_as_illuminant": False,
        }
        for key in contracts
    }
    return contracts["joint_balanced"], contracts, evidence


def render_tiled(encoded: np.ndarray, masks: dict[str, np.ndarray], params: dict, rows: int = 192) -> np.ndarray:
    output = np.empty_like(encoded, dtype=np.float32)
    for start in range(0, encoded.shape[0], rows):
        end = min(encoded.shape[0], start + rows)
        tile_masks = {name: mask[start:end] for name, mask in masks.items()}
        _, _, final = render(encoded[start:end], tile_masks, params)
        output[start:end] = final
    return np.clip(output, 0, 1)


def save_jpeg(path: Path, encoded: np.ndarray) -> None:
    image = Image.fromarray(np.rint(np.clip(encoded, 0, 1) * 255).astype(np.uint8), "RGB")
    image.save(path, "JPEG", quality=96, subsampling=0, icc_profile=None)


def make_contact(paths: list[tuple[str, Path]], output: Path, max_width: int = 620) -> None:
    panels = []
    for title, path in paths:
        with Image.open(path) as source:
            image = source.convert("RGB")
            scale = min(1.0, max_width / image.width)
            panel = image.resize((int(image.width * scale), int(image.height * scale)), Image.Resampling.LANCZOS)
        canvas = Image.new("RGB", (panel.width, panel.height + 44), "#111111")
        canvas.paste(panel, (0, 44))
        ImageDraw.Draw(canvas).text((14, 13), title, fill="white", font=ImageFont.load_default())
        panels.append(canvas)
    height = max(panel.height for panel in panels)
    contact = Image.new("RGB", (sum(panel.width for panel in panels), height), "#111111")
    x = 0
    for panel in panels:
        contact.paste(panel, (x, 0))
        x += panel.width
    contact.save(output, "JPEG", quality=94, subsampling=0)


def metric_summary(source: np.ndarray, output: np.ndarray) -> dict:
    a = analyse(source)
    b = analyse(output)
    return {
        "mean_absolute_rgb_change": float(np.mean(np.abs(output - source))),
        "luminance_before": a["average_luminance"],
        "luminance_after": b["average_luminance"],
        "contrast_before": a["contrast_p90_p10"],
        "contrast_after": b["contrast_p90_p10"],
        "saturation_before": a["average_saturation"],
        "saturation_after": b["average_saturation"],
        "shadow_ratio_before": a["shadow_ratio"],
        "shadow_ratio_after": b["shadow_ratio"],
        "highlight_ratio_before": a["highlight_ratio"],
        "highlight_ratio_after": b["highlight_ratio"],
        "black_ratio_before": a["black_ratio"],
        "black_ratio_after": b["black_ratio"],
        "white_ratio_before": a["white_ratio"],
        "white_ratio_after": b["white_ratio"],
    }


def preview_inputs(encoded: np.ndarray, masks: dict[str, np.ndarray], long_edge: int = 640):
    scale = min(1.0, long_edge / max(encoded.shape[:2]))
    if scale >= 0.999:
        return encoded, masks
    width = max(1, int(round(encoded.shape[1] * scale)))
    height = max(1, int(round(encoded.shape[0] * scale)))
    rgb = np.asarray(
        Image.fromarray(np.rint(encoded * 255).astype(np.uint8), "RGB").resize(
            (width, height), Image.Resampling.LANCZOS
        ),
        np.float32,
    ) / 255.0
    resized_masks = {
        key: np.asarray(
            Image.fromarray(np.rint(np.clip(mask, 0, 1) * 255).astype(np.uint8), "L").resize(
                (width, height), Image.Resampling.BILINEAR
            ),
            np.float32,
        ) / 255.0
        for key, mask in masks.items()
    }
    return rgb, resized_masks


def independent_engineering_objective(source_measurement: dict, rendered: np.ndarray) -> tuple[float, dict]:
    """Engineering proxy only; never reported as human aesthetic preference."""
    measured = analyse(rendered)
    target_luminance = clamp(
        source_measurement["average_luminance"]
        + (source_measurement["luminance_quantiles"][3] - source_measurement["average_luminance"]) * 0.18,
        0.08,
        0.90,
    )
    target_contrast = clamp(
        source_measurement["contrast_p90_p10"]
        + max(0.0, 0.72 - source_measurement["contrast_p90_p10"]) * 0.38,
        0.18,
        0.92,
    )
    endpoint_penalty = max(0.0, measured["black_ratio"] - 0.16) * 5.0
    endpoint_penalty += max(0.0, measured["white_ratio"] - 0.12) * 5.0
    tonal = 1.0 - abs(measured["average_luminance"] - target_luminance) * 1.3
    tonal -= abs(measured["contrast_p90_p10"] - target_contrast) * 1.2
    color_organization = clamp(
        measured["palette_separation"] * 1.8
        + measured["spatial_color_variance"] * 1.6,
        0.0,
        1.0,
    )
    # The first PT-INDEPENDENT-SOLVER-004 run proved that rewarding generic
    # palette separation selects orange-heavy output over the professional T.
    # Keep it as diagnostic evidence, but do not use it as aesthetic truth.
    score = tonal - endpoint_penalty
    return score, {
        "target_luminance": target_luminance,
        "target_contrast": target_contrast,
        "rendered": measured,
        "endpoint_penalty": endpoint_penalty,
        "color_organization": color_organization,
        "score": score,
    }


def monotonic_curve(values: list[float]) -> list[float]:
    result = np.clip(np.asarray(values, np.float32), 0, 1)
    for index in range(1, len(result)):
        result[index] = max(result[index], min(1.0, result[index - 1] + 0.002))
    return result.tolist()


def independent_coordinate_search(
    source: np.ndarray,
    masks: dict[str, np.ndarray],
    initial: dict,
    stage: str,
) -> tuple[dict, list[dict]]:
    preview, preview_masks = preview_inputs(source, masks)
    source_measurement = analyse(preview)
    current = deepcopy(initial)
    current_pixels = render_tiled(preview, preview_masks, current)
    current_score, current_evidence = independent_engineering_objective(source_measurement, current_pixels)
    probes: list[dict] = []
    coordinates: list[tuple[str, float, callable]] = []

    if stage == "tone":
        coordinates.append(("exposure_ev", 0.24, lambda p, d: p.__setitem__("exposure_ev", p["exposure_ev"] + d)))
        for anchor in range(1, 6):
            coordinates.append((
                f"master_curve[{anchor}]", 0.045,
                lambda p, d, anchor=anchor: p.__setitem__(
                    "master_curve", monotonic_curve([
                        value + (d if index == anchor else 0.0)
                        for index, value in enumerate(p["master_curve"])
                    ])
                ),
            ))
    elif stage == "color":
        for hue_index, coverage in enumerate(source_measurement["hue_ratios"]):
            if coverage < 0.004:
                continue
            for component, step in ((0, 0.035), (1, 0.10), (2, 0.10)):
                coordinates.append((
                    f"hsl[{hue_index}][{component}]", step,
                    lambda p, d, h=hue_index, c=component: p["hsl"][h].__setitem__(c, p["hsl"][h][c] + d),
                ))
        if initial["rgb_intensity"] > 0:
            coordinates.append(("rgb_intensity", 0.10, lambda p, d: p.__setitem__("rgb_intensity", p["rgb_intensity"] + d)))
            for channel in range(3):
                for anchor in (1, 3, 5):
                    coordinates.append((
                        f"rgb_curves[{channel}][{anchor}]", 0.045,
                        lambda p, d, channel=channel, anchor=anchor: p["rgb_curves"][channel].__setitem__(
                            anchor, p["rgb_curves"][channel][anchor] + d
                        ),
                    ))
    elif stage == "local":
        for index, regional in enumerate(initial["regional"]):
            for field, step in (("exposure_ev", 0.18), ("contrast", 0.10), ("saturation", 0.10)):
                coordinates.append((
                    f"regional[{index}].{field}", step,
                    lambda p, d, index=index, field=field: p["regional"][index].__setitem__(
                        field, p["regional"][index][field] + d
                    ),
                ))

    for identifier, coarse_step, mutate in coordinates:
        best_direction = 0
        best_contract = current
        best_score = current_score
        best_evidence = current_evidence
        for direction in (-1, 1):
            proposal = deepcopy(current)
            mutate(proposal, direction * coarse_step)
            proposal["exposure_ev"] = clamp(proposal["exposure_ev"], -10, 10)
            proposal["rgb_intensity"] = clamp(proposal["rgb_intensity"], 0, 1)
            proposal["hsl"] = np.clip(np.asarray(proposal["hsl"], np.float32), [-0.5, -1, -1], [0.5, 1, 1]).tolist()
            for row in proposal["rgb_curves"]:
                row[:] = monotonic_curve(row)
            for regional in proposal["regional"]:
                regional["exposure_ev"] = clamp(regional["exposure_ev"], -10, 10)
                regional["contrast"] = clamp(regional["contrast"], 0, 4)
                regional["saturation"] = clamp(regional["saturation"], 0, 2)
            pixels = render_tiled(preview, preview_masks, proposal)
            score, evidence = independent_engineering_objective(source_measurement, pixels)
            probes.append({
                "stage": stage,
                "parameter": identifier,
                "direction": direction,
                "step": coarse_step,
                "score": score,
                "accepted": False,
                "evidence": evidence,
            })
            if score > best_score + 0.0001:
                best_direction = direction
                best_contract = proposal
                best_score = score
                best_evidence = evidence
        if best_direction:
            current = best_contract
            current_score = best_score
            current_evidence = best_evidence
            probes[-(1 if probes[-1]["direction"] == best_direction else 2)]["accepted"] = True
            # One parameter-specific refinement from the accumulated recipe.
            fine_step = coarse_step * 0.5
            proposal = deepcopy(current)
            mutate(proposal, best_direction * fine_step)
            proposal["hsl"] = np.clip(np.asarray(proposal["hsl"], np.float32), [-0.5, -1, -1], [0.5, 1, 1]).tolist()
            for row in proposal["rgb_curves"]:
                row[:] = monotonic_curve(row)
            pixels = render_tiled(preview, preview_masks, proposal)
            score, evidence = independent_engineering_objective(source_measurement, pixels)
            accepted = score > current_score + 0.0001
            probes.append({
                "stage": stage,
                "parameter": identifier,
                "direction": best_direction,
                "step": fine_step,
                "score": score,
                "accepted": accepted,
                "evidence": evidence,
            })
            if accepted:
                current, current_score, current_evidence = proposal, score, evidence
    return current, probes


def main() -> int:
    OUTPUT_ROOT.mkdir(parents=True, exist_ok=True)
    overview_panels = []
    report = {
        "status": "WINDOWS_CONTRACT_PROJECTION_NOT_APPLE_CORE_IMAGE",
        "rule_ids": ["PT-PRODUCTION-001", "PT-RENDER-001", "PT-PARAMETER-FREEDOM-001", "PT-AUTOPHOTOGRAPHY-003", "PT-INDEPENDENT-SOLVER-004"],
        "target_usage": "T is post-hoc evaluation only; it is not supplied to analysis or parameter solving.",
        "scenes": {},
    }
    for scene, definition in SCENES.items():
        source_path: Path = definition["source"]
        if not source_path.exists():
            raise FileNotFoundError(source_path)
        scene_dir = OUTPUT_ROOT / scene
        scene_dir.mkdir(parents=True, exist_ok=True)
        a_path = scene_dir / "A_source_exact_copy.jpg"
        shutil.copyfile(source_path, a_path)
        source = load_rgb(source_path)
        measurement = analyse(source)
        masks = generated_masks(source)
        semantic = load_semantic_masks(definition["mask_folder"], (source.shape[1], source.shape[0]))
        masks.update(semantic)
        regions = mask_statistics(source, masks)
        old_contract = make_old_contract(measurement)
        current_contract, candidate_contracts, decision_evidence = make_joint_autophotography_contracts(
            measurement, regions
        )
        old = render_tiled(source, masks, old_contract)
        current = render_tiled(source, masks, current_contract)
        rendered_candidates = {
            identifier: render_tiled(source, masks, contract)
            for identifier, contract in candidate_contracts.items()
        }
        old_path = scene_dir / "OLD_formal_b_contract_windows.jpg"
        current_path = scene_dir / "CURRENT_B_photographic_master_windows.jpg"
        save_jpeg(old_path, old)
        save_jpeg(current_path, current)
        candidate_paths = {}
        for identifier, pixels in rendered_candidates.items():
            path = scene_dir / f"CANDIDATE_{identifier}_windows.jpg"
            save_jpeg(path, pixels)
            candidate_paths[identifier] = path
        contact_inputs = [
            ("A original", a_path),
            ("CURRENT B projection", current_path),
            ("C1 joint balanced", candidate_paths["joint_balanced"]),
            ("C2 joint depth", candidate_paths["joint_depth"]),
            ("C3 joint open hierarchy", candidate_paths["joint_open_hierarchy"]),
        ]
        candidate_metrics = {
            identifier: metric_summary(source, pixels)
            for identifier, pixels in rendered_candidates.items()
        }
        pairwise = {}
        identifiers = list(rendered_candidates)
        for first_index, first in enumerate(identifiers):
            for second in identifiers[first_index + 1 :]:
                key = f"{first}__{second}"
                pairwise[key] = float(
                    np.mean(np.abs(rendered_candidates[first] - rendered_candidates[second]))
                )
        distinct_pairs = sum(value >= 0.018 for value in pairwise.values())
        exploration_status = (
            "effective_pending_human_review"
            if distinct_pairs >= 2
            else "candidate_generation_failed_insufficient_exploration"
        )
        # One comparable engineering proxy for every joint candidate. It only
        # screens endpoint damage and target organization; human aesthetics stay pending.
        eligible = []
        for identifier, metrics in candidate_metrics.items():
            endpoint_damage = max(0, metrics["black_ratio_after"] - metrics["black_ratio_before"] - 0.025) + max(
                0, metrics["white_ratio_after"] - metrics["white_ratio_before"] - 0.018
            )
            technical_failure = metrics["saturation_after"] > 0.62
            target_contrast = clamp(measurement["contrast_p90_p10"] + decision_evidence[identifier]["structural_demand"] * 0.35, 0, 1)
            objective_signal = 1 - abs(metrics["contrast_after"] - target_contrast)
            if not technical_failure:
                eligible.append((objective_signal - endpoint_damage * 4, identifier, endpoint_damage))
        if not eligible:
            raise RuntimeError(f"{scene}: all candidates failed technical screening")
        eligible.sort(reverse=True)
        selected_identifier = eligible[0][1]
        selected = rendered_candidates[selected_identifier]
        selected_path = scene_dir / "SELECTED_provisional_windows.jpg"
        save_jpeg(selected_path, selected)
        selected_contract = candidate_contracts[selected_identifier]
        tone_contract, tone_search = independent_coordinate_search(
            source, masks, selected_contract, "tone"
        )
        tone_pixels = render_tiled(source, masks, tone_contract)
        color_contract, color_search = independent_coordinate_search(
            source, masks, tone_contract, "color"
        )
        color_pixels = render_tiled(source, masks, color_contract)
        local_contract, local_search = independent_coordinate_search(
            source, masks, color_contract, "local"
        )
        local_pixels = render_tiled(source, masks, local_contract)
        final_contract = local_contract
        final_pixels = local_pixels
        tone_path = scene_dir / "STAGE_tone_independent_windows.jpg"
        color_path = scene_dir / "STAGE_color_independent_windows.jpg"
        local_path = scene_dir / "STAGE_local_independent_windows.jpg"
        final_path = scene_dir / "NEW_B_independent_solver_windows.jpg"
        save_jpeg(tone_path, tone_pixels)
        save_jpeg(color_path, color_pixels)
        save_jpeg(local_path, local_pixels)
        save_jpeg(final_path, final_pixels)
        tone_only_contract = deepcopy(selected_contract)
        tone_only_contract["rgb_curves"] = identity_contract()["rgb_curves"]
        tone_only_contract["rgb_intensity"] = 0.0
        tone_only_contract["hsl"] = identity_contract()["hsl"]
        tone_only_contract["tonal_grade"] = identity_contract()["tonal_grade"]
        color_only_contract = identity_contract()
        color_only_contract["rgb_curves"] = selected_contract["rgb_curves"]
        color_only_contract["rgb_intensity"] = selected_contract["rgb_intensity"]
        color_only_contract["hsl"] = selected_contract["hsl"]
        color_only_contract["tonal_grade"] = selected_contract["tonal_grade"]
        local_only_contract = identity_contract()
        local_only_contract["regional"] = deepcopy(selected_contract["regional"])
        ablation_contracts = {
            "tone_only": tone_only_contract,
            "color_only": color_only_contract,
            "local_light_only": local_only_contract,
        }
        ablation_paths = {}
        for identifier, contract in ablation_contracts.items():
            path = scene_dir / f"ABLATION_{identifier}_windows.jpg"
            save_jpeg(path, render_tiled(source, masks, contract))
            ablation_paths[identifier] = path
        contact_inputs.append((f"SELECTED provisional: {selected_identifier}", selected_path))
        contact_inputs.extend([
            ("independent tone", tone_path),
            ("independent color", color_path),
            ("independent local/final", final_path),
        ])
        contact_inputs.extend([
            ("tone only", ablation_paths["tone_only"]),
            ("color only", ablation_paths["color_only"]),
            ("local light only", ablation_paths["local_light_only"]),
        ])
        target_path = definition["target"]
        target_record = None
        if target_path is not None and target_path.exists():
            copied_target = scene_dir / "T_reference_posthoc_exact_copy.jpg"
            shutil.copyfile(target_path, copied_target)
            contact_inputs.append(("T post-hoc reference", copied_target))
            target = load_rgb(target_path)
            if target.shape == final_pixels.shape:
                target_record = {
                    "sha256": sha256(target_path),
                    "previous_selected_to_target_rgb_mae": float(np.mean(np.abs(selected - target))),
                    "independent_final_to_target_rgb_mae": float(np.mean(np.abs(final_pixels - target))),
                    "candidate_to_target_rgb_mae": {
                        identifier: float(np.mean(np.abs(pixels - target)))
                        for identifier, pixels in rendered_candidates.items()
                    },
                    "old_to_target_rgb_mae": float(np.mean(np.abs(old - target))),
                }
            else:
                target_record = {"sha256": sha256(target_path), "comparison": "dimension_mismatch"}
        comparison_path = scene_dir / "A_CURRENT_CANDIDATES_SELECTED_T_posthoc_comparison.jpg"
        make_contact(contact_inputs, comparison_path)
        overview_panels.extend([
            (f"{scene} A", a_path),
            (f"{scene} PREVIOUS", selected_path),
            (f"{scene} TONE", tone_path),
            (f"{scene} COLOR", color_path),
            (f"{scene} LOCAL", local_path),
            (f"{scene} NEW", final_path),
        ])
        scene_report = {
            "source": {"path": str(source_path), "sha256": sha256(source_path)},
            "measurement": measurement,
            "region_measurement": regions,
            "old_contract": old_contract,
            "current_contract": current_contract,
            "candidate_contracts": candidate_contracts,
            "ablation_contracts": ablation_contracts,
            "decision_evidence": decision_evidence,
            "old_metrics": metric_summary(source, old),
            "current_metrics": metric_summary(source, current),
            "candidate_metrics": candidate_metrics,
            "pairwise_candidate_rgb_mae": pairwise,
            "target_exploration_status": exploration_status,
            "selected_identifier": selected_identifier,
            "selection_basis": "provisional_engineering_proxy_only_not_aesthetic_preference",
            "independent_solver": {
                "tone_contract": tone_contract,
                "color_contract": color_contract,
                "local_and_final_contract": final_contract,
                "tone_search": tone_search,
                "color_search": color_search,
                "local_search": local_search,
                "tone_metrics": metric_summary(source, tone_pixels),
                "color_metrics": metric_summary(source, color_pixels),
                "local_metrics": metric_summary(source, local_pixels),
                "final_metrics": metric_summary(source, final_pixels),
                "status": "engineering_proxy_selected_pending_human_aesthetic_review",
            },
            "selection_evidence": [
                {"identifier": identifier, "engineering_signal": score, "endpoint_damage": damage}
                for score, identifier, damage in eligible
            ],
            "technical_status": "WINDOWS_SCREENING_ONLY_APPLE_AND_HUMAN_REVIEW_PENDING",
            "human_aesthetic_status": "pending_human_review",
            "target_posthoc": target_record,
        }
        (scene_dir / "parameters_and_evidence.json").write_text(
            json.dumps(scene_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        report["scenes"][scene] = scene_report
    make_contact(overview_panels, OUTPUT_ROOT / "all_scene_A_PREVIOUS_STAGES_NEW_overview.jpg", max_width=420)
    (OUTPUT_ROOT / "execution_evidence.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    (OUTPUT_ROOT / "README.txt").write_text(
        "Windows contract projection only; not Apple Core Image or iPhone evidence.\n"
        "All candidates and independent-search stages read only A and locally available masks. Autumn T is copied and compared only after every stage is rendered.\n"
        "The independent solver probes tone, valid 24-HSL coordinates and local controls separately. Selection remains a provisional engineering proxy, not a professional aesthetic score.\n"
        "Human aesthetic status: pending_human_review.\n",
        encoding="utf-8",
    )
    print(OUTPUT_ROOT)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
