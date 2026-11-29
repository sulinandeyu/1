#!/usr/bin/env python3
"""Render the production-B photographic-master contract on four local photos.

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
OUTPUT_ROOT = ROOT / "output" / "production_b_photographic_master_20261128"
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


def main() -> int:
    OUTPUT_ROOT.mkdir(parents=True, exist_ok=True)
    overview_panels = []
    report = {
        "status": "WINDOWS_CONTRACT_PROJECTION_NOT_APPLE_CORE_IMAGE",
        "rule_ids": ["PT-PRODUCTION-001", "PT-RENDER-001", "PT-AUTOCOLOR-001"],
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
        new_contract, decision_evidence = make_new_contract(measurement, regions)
        old = render_tiled(source, masks, old_contract)
        new = render_tiled(source, masks, new_contract)
        old_path = scene_dir / "OLD_formal_b_contract_windows.jpg"
        new_path = scene_dir / "NEW_photographic_master_windows.jpg"
        save_jpeg(old_path, old)
        save_jpeg(new_path, new)
        contact_inputs = [("A original", a_path), ("OLD formal-B projection", old_path), ("NEW photographic master", new_path)]
        target_path = definition["target"]
        target_record = None
        if target_path is not None and target_path.exists():
            copied_target = scene_dir / "T_reference_posthoc_exact_copy.jpg"
            shutil.copyfile(target_path, copied_target)
            contact_inputs.append(("T post-hoc reference", copied_target))
            target = load_rgb(target_path)
            if target.shape == new.shape:
                target_record = {
                    "sha256": sha256(target_path),
                    "new_to_target_rgb_mae": float(np.mean(np.abs(new - target))),
                    "old_to_target_rgb_mae": float(np.mean(np.abs(old - target))),
                }
            else:
                target_record = {"sha256": sha256(target_path), "comparison": "dimension_mismatch"}
        comparison_path = scene_dir / "A_OLD_NEW_T_posthoc_comparison.jpg"
        make_contact(contact_inputs, comparison_path)
        overview_panels.extend([(f"{scene} A", a_path), (f"{scene} OLD", old_path), (f"{scene} NEW", new_path)])
        scene_report = {
            "source": {"path": str(source_path), "sha256": sha256(source_path)},
            "measurement": measurement,
            "region_measurement": regions,
            "old_contract": old_contract,
            "new_contract": new_contract,
            "decision_evidence": decision_evidence,
            "old_metrics": metric_summary(source, old),
            "new_metrics": metric_summary(source, new),
            "technical_status": "WINDOWS_SCREENING_ONLY_APPLE_AND_HUMAN_REVIEW_PENDING",
            "human_aesthetic_status": "pending_human_review",
            "target_posthoc": target_record,
        }
        (scene_dir / "parameters_and_evidence.json").write_text(
            json.dumps(scene_report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        report["scenes"][scene] = scene_report
    make_contact(overview_panels, OUTPUT_ROOT / "four_scene_A_OLD_NEW_overview.jpg", max_width=420)
    (OUTPUT_ROOT / "execution_evidence.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    (OUTPUT_ROOT / "README.txt").write_text(
        "Windows contract projection only; not Apple Core Image or iPhone evidence.\n"
        "NEW reads only A and locally available masks. Autumn T is copied and compared only after NEW is rendered.\n"
        "Human aesthetic status: pending_human_review.\n",
        encoding="utf-8",
    )
    print(OUTPUT_ROOT)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
