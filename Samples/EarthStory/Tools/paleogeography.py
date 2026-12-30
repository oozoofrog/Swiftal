"""Build EarthStory's offline numeric globe data. See ../README.md for inputs.

The runtime needs only the two compiled grids and Swift. No model or plotting
software ships with the app. All grids run west to east from -180 degrees and
north to south from 90 degrees. Flags distinguish nodes from cell centres.
"""
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile
import re
import struct
import sys

from netCDF4 import Dataset
import numpy as np
import pygplates as gplates
from scipy.ndimage import gaussian_filter, map_coordinates
from shapely import Polygon, contains_xy


SAMPLE = Path(__file__).resolve().parents[1]
DATA = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(".build/earth-paleo")
MA = 1_000_000


def centres(width):
    lat, lon = np.indices((width // 2, width), dtype=np.float32) + 0.5
    return 90 - lat * (360 / width), lon * (360 / width) - 180


def noise_fields(width, seed):
    """Sample periodic 3-D noise on the *sphere* so seams and poles match."""
    lat, lon = map(np.deg2rad, centres(width))
    normal = np.stack([np.cos(lon)*np.cos(lat), np.sin(lon)*np.cos(lat), np.sin(lat)])
    rng = np.random.default_rng(seed)
    field = rng.standard_normal((64, 64, 64), dtype=np.float32)

    def noise(point):
        return map_coordinates(field, point, mode="grid-wrap", order=1)

    def fractal(point, layers, drop=0.53):
        return sum(drop**i * noise(point * (2.03**i)) for i in range(layers))

    # Distort high frequencies more than low frequencies for ragged coasts.
    warp = np.stack([fractal(normal * 3 + j, 5) for j in (9, 28, 45)])
    p = normal + 0.135 * warp
    broad = fractal(2.6 * p, 7)
    grain = fractal(25 * p, 4)
    fracture = abs(fractal(4.6 * p + 8, 6, 0.49))
    return broad, grain, fracture


def early_earth():
    # Visual concepts. The first two fields are heat, not Earth altimetry.
    for number, age in enumerate((4540, 4500, 4400, 3450, 2330)):
        field, grain, fault = noise_fields(1080 if number < 2 else 720, age)
        if number < 2:
            heat = (0.19 if number == 0 else 0.43) + 0.21*field + 0.10*grain
            heat += 0.61 * np.exp(-fault * (8 if number == 0 else 4))
            yield age*MA, np.rint(255 * np.clip(heat, 0, 1)).astype("u1")
        else:
            freeboard = field - (0.78, 0.66, 0.46)[number-2]
            mountains = 1 + 0.6 * np.exp(-3*fault) + 0.13 * grain
            yield age*MA, encode(freeboard * (3000 if age == 4400 else 2200) * mountains)


def encode(z):
    """Same signed square-root scale as the modern relief grid."""
    if not np.isfinite(z).all():
        raise ValueError("Unmapped grid point")
    norm = np.clip(np.where(z >= 0, z/7000, -z/9000), 0, 1)
    level = np.rint(127 * np.sqrt(norm))
    return np.where(z >= 0, 128+level, 127-level).astype("u1")


def model_file(zipped, folder, name):
    # Extract named numerical inputs only, never arbitrary archive paths.
    target = Path(folder) / Path(name).name
    target.write_bytes(zipped.read(name))
    return str(target)


def precambrian():
    """Reconstruct continental crust polygons, then illustrate surface relief."""
    with TemporaryDirectory() as folder, ZipFile(DATA / "cao.zip") as archive:
        def path(name):
            return model_file(archive, folder, "1.8Ga_model_GSF/" + name)

        rotations = gplates.RotationModel([path("1800_1000_rotfile.rot"), path("1000_0_rotfile.rot")])
        features = gplates.FeatureCollection(path("COBfile_1800_0.gpml"))

    field, grain, fault = noise_fields(360, 84)
    lat, lon = centres(360)
    wrapper = gplates.DateLineWrapper()
    for ma in [*range(1800, 700, -50), 700, 660, 635, 600, 580]:
        reconstructed = []
        gplates.reconstruct(features, rotations, reconstructed, ma)
        crust = np.zeros(lat.shape, dtype=bool)
        for feature in reconstructed:
            for part in wrapper.wrap(feature.get_reconstructed_geometry(), 0.5):
                outline = [point.to_lat_lon()[::-1] for point in part.get_exterior_points()]
                holes = [[p.to_lat_lon()[::-1] for p in part.get_interior_points(i)]
                         for i in range(part.get_number_of_interior_rings())]
                polygon = Polygon(outline, holes)
                west, south, east, north = polygon.bounds
                box = np.s_[int(90-north):int(91-south), int(180+west):int(181+east)]
                crust[box] |= contains_xy(polygon, lon[box], lat[box])
        # A continental boundary can be submerged. Neither the shoreline nor
        # the elevation of this early crust is a measurement from the model.
        margin = gaussian_filter(crust.astype("f4"), 2.5, mode=("nearest", "wrap"))
        shelves = gaussian_filter(crust.astype("f4"), 7, mode=("nearest", "wrap"))
        coast = margin * 3200 + shelves * 1350 - 3740
        relief = field * 650 + grain * 300 + 950 * np.exp(-4*fault)
        yield ma*MA, encode(coast + relief)


def downsample_nodes(z, step):
    """Preserve model nodes at multiples of 0.5 degrees and remove +180°."""
    assert z.shape == (360*step+1, 720*step+1)
    return np.asarray(z[::step, :-1:step])


def paleomap():
    with ZipFile(DATA / "dem6.zip") as archive:
        grids = {}
        for name in archive.namelist():
            match = re.search(r"_([\d.]+)Ma\.nc$", name)
            if match and not name.startswith("__MACOSX/"):
                grids[int(float(match[1])*MA)] = name
        for age, name in sorted(grids.items(), reverse=True):
            if age == 0:
                continue
            with Dataset("paleomap.nc", memory=archive.read(name)) as dataset:
                z = dataset["z"][:]
                assert np.isclose(dataset["latitude"][0], 90)
                assert np.isclose(dataset["longitude"][0], -180)
                assert not np.ma.getmaskarray(z).any()
                # Smooth isolated spikes before decimating the 6' source.
                smoothed = gaussian_filter(z.data, 1.45, mode=("nearest", "wrap"))
                yield age, encode(downsample_nodes(smoothed, 5))


def glaciation():
    with Dataset(DATA / "PaleoMIST.nc") as dataset:
        # One additional illustrative coastline for the 300 ka human story.
        # Apply the rounded Spratt & Lisiecki short-stack value to present
        # topography without inferring an ice distribution at this date.
        base = downsample_nodes(dataset["paleo_topography"][-1, ::-1, :], 2)
        yield 300_000, encode(base + 43), None
        for i, year in enumerate(-dataset["time"][:].astype(int)):
            if year == 0 or (year > 30_000 and year % 10_000):
                continue
            z = downsample_nodes(dataset["paleo_topography"][i, ::-1, :], 2)
            ice = downsample_nodes(dataset["ice_thickness"][i, ::-1, :], 2)
            yield int(year), encode(z), np.packbits(ice > 25, bitorder="little")


def site_coordinates():
    """Reproduce the present site → palaeocoordinate table in Paleogeography.swift."""
    with TemporaryDirectory() as folder, ZipFile(DATA / "plate.zip") as archive:
        rotations = gplates.RotationModel(model_file(archive, folder, "m06c9h_3id_forPgeog_19o_r1c.rot"))
        polygons = model_file(archive, folder, "PALEOMAP_PlatePolygons__forPgeog_v19o.gpml")
        plates = gplates.PlatePartitioner(polygons, rotations)
    for ma, lat, lon in [(540, -30.9, 138.3), (510, 51.44, -116.47),
                         (390, 51.18, -3.4), (250, 69.35, 88.2),
                         (150, 48.89, 10.99), (65, 21.35, -89.53), (5, 11.13, 40.61)]:
        point = gplates.PointOnSphere(lat, lon)
        plate = plates.partition_point(point).get_feature().get_reconstruction_plate_id()
        x, y = (rotations.get_rotation(ma, plate)*point).to_lat_lon()
        print(f"{ma} Ma  plate {plate}  Site({x:.2f}, {y:.2f})")


def pack_grid(grid):
    """PackBits runs and literal spans of up to 128 elevation samples."""
    values = grid.ravel()
    changes = np.flatnonzero(values[:-1] != values[1:]) + 1
    edges = np.r_[0, changes, values.size]
    repeats = np.flatnonzero(np.diff(edges) >= 3)
    encoded = bytearray()
    raw = values.tobytes()
    cursor = 0

    def literals(end):
        nonlocal cursor
        while cursor < end:
            n = min(128, end-cursor)
            encoded.append(n-1)
            encoded.extend(raw[cursor:cursor+n])
            cursor += n

    for i in repeats:
        start, end = int(edges[i]), int(edges[i+1])
        literals(start)
        while end-cursor >= 3:
            length = min(128, end-cursor)
            encoded.extend((257-length, raw[cursor]))
            cursor += length
    literals(len(raw))
    return encoded


def main():
    site_coordinates()
    output = bytearray(b"ESG2")
    previous = 5_000*MA
    count = 0

    def add(age, grid, ice=None):
        nonlocal previous, count
        h, w = grid.shape
        assert 0 < age < previous and h in (w//2, w//2+1) and grid.dtype == np.uint8
        previous = age
        count += 1
        nodal = h == w//2 + 1
        compressed = nodal and age >= 5*MA
        flags = int(ice is not None) | (int(nodal) << 1) | (int(compressed) << 2)
        payload = pack_grid(grid) if compressed else grid.tobytes()
        output.extend(struct.pack("<QHHI", age, w, flags, len(payload)))
        output.extend(payload)
        if ice is not None:
            assert ice.size*8 == grid.size
            output.extend(ice.tobytes())

    for stage in (early_earth, precambrian, paleomap, glaciation):
        for frame in stage():
            add(*frame)
        print(stage.__name__, count, "frames", len(output), "bytes")
    (SAMPLE / "Resources" / "Paleogeography.bin").write_bytes(output)


if __name__ == "__main__":
    main()
