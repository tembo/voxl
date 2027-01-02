# Renders the wallpaper, a sea of little cubes: blender -b -P voxels.py -- <width> <samples> <out.png>
import bpy, math, sys, random
width, samples, out = sys.argv[sys.argv.index('--') + 1:]
width = int(width); random.seed(4)
bpy.ops.wm.read_factory_settings(use_empty=True)
S = bpy.context.scene; S.render.engine = 'CYCLES'; C = S.cycles
C.samples = int(samples); C.use_denoising = True; C.max_bounces = 6; C.device = 'CPU'
S.render.resolution_x, S.render.resolution_y = width, width * 5 // 8
S.view_settings.view_transform = 'Standard'; S.render.image_settings.file_format = 'PNG'; S.render.filepath = out
lin = lambda h: [((v / 12.92) if v <= .04045 else ((v + .055) / 1.055) ** 2.4) for v in (int(h[i:i + 2], 16) / 255 for i in (1, 3, 5))]
def ramp(t, cs):
    t = min(max(t, 0), 1) * (len(cs) - 1); i = min(int(t), len(cs) - 2); f = t - i
    return [a + (b - a) * f for a, b in zip(lin(cs[i]), lin(cs[i + 1]))]
bpy.ops.mesh.primitive_cube_add(size=1); base = bpy.context.object
base.scale = (1, 1, 6); bpy.ops.object.transform_apply(scale=True)
mod = base.modifiers.new('b', 'BEVEL'); mod.width = .09; mod.segments = 4; bpy.ops.object.modifier_apply(modifier='b'); bpy.ops.object.shade_smooth()
mesh = base.data; bpy.data.objects.remove(base)
mat = bpy.data.materials.new('m'); mat.use_nodes = True; nt = mat.node_tree; P = nt.nodes['Principled BSDF']
info = nt.nodes.new('ShaderNodeObjectInfo'); nt.links.new(info.outputs['Color'], P.inputs['Base Color'])
P.inputs['Roughness'].default_value = .32; P.inputs['Coat Weight'].default_value = .5; P.inputs['Coat Roughness'].default_value = .12
mesh.materials.append(mat)
def cube(x, y, z, color, s):
    o = bpy.data.objects.new('c', mesh); o.location = (x, y, z); o.scale = (s, s, 1); o.color = (*color, 1); S.collection.objects.link(o)
def light(kind, energy, color, rot, size=.1):
    l = bpy.data.lights.new('l', kind); l.energy = energy; l.color = color
    if kind == 'SUN': l.angle = size
    o = bpy.data.objects.new('l', l); o.rotation_euler = [math.radians(a) for a in rot]; S.collection.objects.link(o)
w = bpy.data.worlds.new('w'); S.world = w; w.use_nodes = True; B = w.node_tree.nodes['Background']
cam = bpy.data.cameras.new('c'); co = bpy.data.objects.new('c', cam); S.collection.objects.link(co); S.camera = co; cam.type = 'ORTHO'
# The land is laid out for the shot, as the window hides the middle: blue water behind it and the menu
# bar, and warm hills that rise around it. `u` and `v` go from -1 to 1 across the picture.
WIDE, TILT = 25, math.radians(50)
colors, relief = ['#0839c9', '#0f63f5', '#2f93ff', '#7cc8ff', '#ffd3a6', '#ff9a45', '#ff6420', '#ee3515'], 7.0
bump = lambda u, v, x, y, sx, sy: math.exp(-((u - x) / sx) ** 2 - ((v - y) / sy) ** 2)
R = 30
for i in range(-R, R + 1):
    for j in range(-R, R + 1):
        u, v = (i + j) / math.sqrt(2) / (WIDE / 2), (j - i) / math.sqrt(2) * math.cos(TILT) / (WIDE / 3.2)
        if abs(u) > 1.3 or v > 1.5 or v < -2.2: continue
        t = (.20 + .78 * bump(u, v, -1.0, -.75, .42, .75) + .70 * bump(u, v, 1.02, -.15, .36, .75) + .35 * bump(u, v, .25, -1.35, .55, .5)
             + .16 * bump(u, v, -.45, 1.15, .5, .35) + .055 * math.sin(i * .55 + j * .2) + .045 * math.sin(j * .6 - i * .25 + 1))
        t = min(max(t + random.uniform(-.035, .035), 0), 1)
        h = round(t * relief * 3) / 3
        cube(i, j, h - 3, ramp(t + random.uniform(-.03, .03), colors), s=.96)
co.rotation_euler = (TILT, 0, math.radians(45)); cam.ortho_scale = WIDE; d = 60
co.location = (d * math.sin(TILT) * math.sqrt(.5), -d * math.sin(TILT) * math.sqrt(.5), d * math.cos(TILT) + relief * .3)
B.inputs[0].default_value = (.50, .70, 1, 1); B.inputs[1].default_value = .62; light('SUN', 4.3, (1, .86, .70), (57, 0, -12), .05)
bpy.ops.render.render(write_still=True)
