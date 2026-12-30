// Convert the geographic datasets listed in README.md to a compact offline
// elevation lookup table. Run with Node from the repository root.
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs'
import { join } from 'node:path'

const input = process.argv[2] ?? '.build/earth-data'
const output = new URL('../Resources/', import.meta.url)
const w = 2880, h = 1440
const grid = Buffer.alloc(w * h)
const heights = readFileSync(join(input, 'elevation.dat'))
if (heights.length !== 4320 * 2160 * 2 || heights.readInt16BE(0) !== -4290) {
  throw Error('Expected the big-endian NOAA ETOPO5.DAT grid')
}

// Scan each polygon separately. Even–odd winding includes interior rings.
function trace(name, value) {
  const geo = JSON.parse(readFileSync(join(input, name + '.geojson'), 'utf8'))
  for (const {geometry: g} of geo.features) {
    const polygons = g.type === 'Polygon' ? [g.coordinates] : g.coordinates
    for (const rings of polygons) {
      const rows = new Map()
      for (const ring of rings) {
        const xy = ring.map(([lon, lat]) => [(lon + 180)*8 - 0.5, (90 - lat)*8 - 0.5])
        for (let i = 1; i < xy.length; i++) {
          const [a,b] = xy[i-1], [c,d] = xy[i]
          for (let y = Math.ceil(Math.min(b,d)); y < Math.max(b,d); ++y) {
            if (!rows.has(y)) rows.set(y, [])
            rows.get(y).push(a + (y-b)*(c-a)/(d-b))
          }
        }
      }
      for (const [row, edges] of rows) {
        edges.sort((a,b) => a-b)
        for (let i = 1; i < edges.length; i+=2) {
          grid.fill(value, row*w + Math.max(0, Math.ceil(edges[i-1])),
                           row*w + Math.min(w, Math.ceil(edges[i])))
        }
      }
    }
  }
}
trace('land', 1)
trace('lakes', 0)

function altitude(x, y) {
  return heights.readInt16BE((Math.min(2159, y)*4320 + (x+2160)%4320)*2)
}
for (let i = 0; i < grid.length; i++) {
  const x = (i%w + 0.5)*1.5, y = (Math.floor(i/w) + 0.5)*1.5
  const a = Math.floor(x), b = Math.floor(y)
  const s = x-a, t = y-b
  const m = (1-t)*((1-s)*altitude(a,b) + s*altitude(a+1,b)) +
                t*((1-s)*altitude(a,b+1) + s*altitude(a+1,b+1))
  const land = grid[i] === 1
  const u = Math.min(1, Math.max(0, land ? m/7000 : -m/9000))
  const level = Math.round(Math.sqrt(u)*127)
  grid[i] = land ? 128+level : 127-level
}
mkdirSync(output, {recursive: true})
writeFileSync(new URL('Relief.bin', output), grid)
console.log(w,h,grid.length)
