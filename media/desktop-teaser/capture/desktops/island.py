# A small voxel island, built in Blender and shown in its own interface.
import bpy, math, random
from mathutils import Euler
random.seed(3)
for o in list(bpy.data.objects): bpy.data.objects.remove(o)
def mat(n,c):
    m=bpy.data.materials.new(n); m.diffuse_color=(*[((int(c[i:i+2],16)/255)**2.2) for i in (1,3,5)],1); m.roughness=.8; return m
M={n:mat(n,c) for n,c in dict(Grass='#8fb04f',Grass2='#a3c160',Sand='#e6cf9a',Rock='#8b8a86',Rock2='#a5a39d',Snow='#f4f6f7',Water='#5fa9c9',Trunk='#7a5538',Leaf='#4f8a4b',Leaf2='#639c55',Roof='#c8553d',Wall='#f1e6d0',Door='#6b4a34',Lamp='#f3c34f').items()}
bpy.ops.mesh.primitive_cube_add(size=.96); proto=bpy.context.object; b=proto.modifiers.new('Bevel','BEVEL'); b.width=.05; b.segments=2; bpy.ops.object.modifier_apply(modifier='Bevel'); me=proto.data; bpy.data.objects.remove(proto)
meshes={}
for n,m in M.items(): x=me.copy(); x.name=n; x.materials.append(m); meshes[n]=x
cols={k:bpy.data.collections.new(k) for k in ('Terrain','Trees','House','Water')}
for c in cols.values(): bpy.context.scene.collection.children.link(c)
def put(n,x,y,z,c): o=bpy.data.objects.new(n,meshes[n]); o.location=(x,y,z); cols[c].objects.link(o)
R=9; top={}
for x in range(-R,R+1):
    for y in range(-R,R+1):
        d=math.hypot(x,y)+.8*math.sin(x*.9+1)+.7*math.cos(y*.8)
        if d>R: continue
        h=1.6+5.4*math.exp(-((x+3)**2+(y-3)**2)/9)-max(0,d-6)*.5+.5*math.sin(x*.7)*math.cos(y*.6); h=max(0,int(round(h))); top[x,y]=h
        for z in range(max(0,h-2),h+1):
            put('Snow' if z>=6 else random.choice(['Rock','Rock2']) if z>=4 else 'Sand' if h==0 else random.choice(['Grass','Grass2']) if z==h else 'Rock',x,y,z,'Terrain')
for x in range(-R-3,R+4):
    for y in range(-R-3,R+4):
        if (x,y) not in top and math.hypot(x,y)<R+3: put('Water',x,y,-.35,'Water')
for x,y in [(5,-3),(6,1),(3,5),(-6,-2),(-4,-5),(1,-6),(6,4),(-7,2)]:
    if top.get((x,y),0)<1 or top[x,y]>3: continue
    z=top[x,y]
    for i in (1,2): put('Trunk',x,y,z+i,'Trees')
    for dx in (-1,0,1):
        for dy in (-1,0,1):
            put(random.choice(['Leaf','Leaf2']),x+dx,y+dy,z+3,'Trees')
            if abs(dx)+abs(dy)<2: put('Leaf2',x+dx,y+dy,z+4,'Trees')
    put('Leaf',x,y,z+5,'Trees')
for x in range(0,4):
    for y in range(-3,1):
        for z in range(3,5): put('Door' if (x,y,z)==(1,-3,3) else 'Lamp' if (x,y,z)==(3-0,-2,4) else 'Wall',x,y,z,'House')
        put('Roof',x,y,5,'House')
        if 0<x<3: put('Roof',x,y,6,'House')
cam=bpy.data.objects.new('Camera',bpy.data.cameras.new('Camera')); cam.location=(28,-28,24); cam.rotation_euler=(1.05,0,.785); bpy.context.scene.collection.objects.link(cam); bpy.context.scene.camera=cam
sun=bpy.data.objects.new('Sun',bpy.data.lights.new('Sun','SUN')); sun.location=(6,-9,16); bpy.context.scene.collection.objects.link(sun)
p=bpy.context.preferences; p.view.show_splash=False; p.view.ui_scale=1.0; p.view.show_developer_ui=False
def look():
    for a in bpy.context.window.screen.areas:
        if a.type=='VIEW_3D':
            v=a.spaces[0]; v.shading.type='SOLID'; v.shading.color_type='MATERIAL'; v.shading.show_shadows=True; v.shading.show_cavity=True; v.shading.cavity_type='BOTH'; v.shading.light='STUDIO'
            r=v.region_3d; r.view_perspective='PERSP'; r.view_location=(0,0,1.5); r.view_distance=32; v.overlay.show_extras=False
            r.view_rotation=Euler((math.radians(62),0,math.radians(35))).to_quaternion()
    bpy.ops.object.select_all(action='DESELECT')
bpy.app.timers.register(look,first_interval=1.5)
