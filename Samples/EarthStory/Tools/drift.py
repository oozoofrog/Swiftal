"""Build the spherical velocity and ice-margin fields for EarthStory.

Run after paleogeography.py with the same input directory. Elevations stay
in the original map archive. This companion contains no rendered images.
"""
import struct
from tempfile import TemporaryDirectory
from zipfile import ZipFile

import numpy as np
import pygplates as g
from scipy.ndimage import distance_transform_edt, gaussian_filter, map_coordinates
from shapely import Polygon, contains_xy

from paleogeography import DATA, MA, SAMPLE, centres, model_file


def read_maps():
    data = (SAMPLE / "Resources" / "Paleogeography.bin").read_bytes()
    assert data.startswith(b"ESG2")
    offset = 4
    while offset < len(data):
        age, width, flags, length = struct.unpack_from("<QHHI", data, offset)
        offset += 16 + length
        ice = None
        if flags & 1:
            size = width * (width//2 + 1) // 8
            ice = np.unpackbits(np.frombuffer(data, "u1", size, offset),
                                bitorder="little").reshape(-1, width)
            offset += size
        yield age, ice
    assert offset == len(data)
    yield 0, None


def load_model(ancient):
    name = "cao.zip" if ancient else "plate.zip"
    with TemporaryDirectory() as directory, ZipFile(DATA / name) as archive:
        def source(path):
            return model_file(archive, directory, path)
        if ancient:
            rotations = [source("1.8Ga_model_GSF/1800_1000_rotfile.rot"),
                         source("1.8Ga_model_GSF/1000_0_rotfile.rot")]
            features = source("1.8Ga_model_GSF/COBfile_1800_0.gpml")
        else:
            rotations = [source("m06c9h_3id_forPgeog_19o_r1c.rot")]
            features = source("PALEOMAP_PlatePolygons__forPgeog_v19o.gpml")
        return g.RotationModel(rotations), g.FeatureCollection(features)


def plate_velocity(model, a, b, width=180):
    """East/north components of finite-stage angular motion at the midpoint."""
    rotations, features = model
    lat, lon = centres(width)
    wrapper = g.DateLineWrapper()
    shapes = []
    g.reconstruct(features, rotations, shapes, (a+b)/2)
    plates = np.full(lat.shape, -1, dtype=int)
    # The smaller polygons describe local plates within larger ones.
    pieces = [(s.get_reconstructed_geometry(), s.get_feature().get_reconstruction_plate_id())
              for s in shapes if isinstance(s.get_reconstructed_geometry(), g.PolygonOnSphere)]
    for shape, plate in sorted(pieces, key=lambda pair: -pair[0].get_area()):
        for part in wrapper.wrap(shape, 1.0):
            ring = [p.to_lat_lon()[::-1] for p in part.get_exterior_points()]
            holes = [[p.to_lat_lon()[::-1] for p in part.get_interior_points(i)]
                     for i in range(part.get_number_of_interior_rings())]
            polygon = Polygon(ring, holes)
            west, south, east, north = polygon.bounds
            step = 360/width
            box = np.s_[int((90-north)/step):int((90-south)/step)+1,
                        int((west+180)/step):int((east+180)/step)+1]
            plates[box][contains_xy(polygon, lon[box], lat[box])] = plate

    rates = np.zeros((*lat.shape, 3), dtype="f8")
    for plate in np.unique(plates[plates >= 0]):
        rotation = rotations.get_rotation(b, int(plate), a, 0, use_identity_for_missing_plate_ids=False)
        if rotation is None:
            continue
        pole, angle = rotation.get_euler_pole_and_angle()
        # Choose the short rotation, including across the date line.
        angle = (angle + np.pi) % (2*np.pi) - np.pi
        rates[plates == plate] = angle * np.array(pole.to_xyz())

    # Extend motion across adjacent continental shelves. Decay into open
    # ocean and soften the jump at plate boundaries over roughly one cell.
    def smooth(field, sigma):
        return gaussian_filter(field, sigma, mode=("nearest", "wrap"))
    weight = smooth((plates >= 0).astype(float), 1.4)
    for component in np.moveaxis(rates, 2, 0):
        extended = smooth(component, 1.4) / np.maximum(weight, 0.12)
        component[:] = smooth(np.where(plates >= 0, component, extended), 0.65)

    # Project omega x position onto the local east and north basis.
    x, y, z = np.moveaxis(rates, 2, 0)
    phi, lam = np.deg2rad(lat), np.deg2rad(lon)
    east = z*np.cos(phi) - np.sin(phi)*(x*np.cos(lam) + y*np.sin(lam))
    north = x*np.sin(lam) - y*np.cos(lam)
    tangent = np.stack([east, north], axis=-1)
    # Do not fling a disappearing microplate across the planet at a model
    # discontinuity. Cap extreme outliers while preserving their directions.
    cap = np.deg2rad(24 if a > 540 else 8)
    tangent *= cap / np.maximum(cap, np.linalg.norm(tangent, axis=2, keepdims=True))
    return cap, np.rint(128 + 127*tangent/cap).astype("u1")


def ice_distance(ice, width=360):
    """Signed distance in grid cells with the date line treated as periodic."""
    if ice is None:
        return np.zeros((width//2, width), "u1")
    lat, lon = centres(width)
    mask = map_coordinates(ice.astype("f4"), ((90-lat)*2, (180+lon)*2), order=1) >= 0.5
    pad = 32
    mask = np.pad(mask, ((0, 0), (pad, pad)), mode="wrap")
    d = (distance_transform_edt(mask)-distance_transform_edt(~mask))[:, pad:-pad]
    return np.clip(np.rint(128 + 4*(d - np.sign(d)*0.5)), 0, 255).astype("u1")


def main():
    maps = list(read_maps())
    models = {ancient: load_model(ancient) for ancient in (True, False)}
    out = bytearray(b"ESF1")
    for i, ((a, ice_a), (b, ice_b)) in enumerate(zip(maps, maps[1:])):
        if 580*MA < a <= 1800*MA or 5*MA < a <= 540*MA:
            scale, field = plate_velocity(models[a > 540*MA], a/MA, b/MA)
        elif ice_a is not None or ice_b is not None:
            scale = 0
            field = np.stack([ice_distance(ice_a), ice_distance(ice_b)], axis=-1)
        else:
            # No defensible plate path between unrelated reconstruction models.
            continue
        out.extend(struct.pack("<QQfH", a, b, scale, field.shape[1]))
        out.extend(field.tobytes())
        if i % 20 == 0:
            print(i, a, "to", b)
    (SAMPLE / "Resources" / "Drift.bin").write_bytes(out)
    print(len(out), "bytes")


if __name__ == "__main__":
    main()
