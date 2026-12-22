from pathlib import Path
import json, subprocess,sys,shlex
from PIL import Image,ImageDraw,ImageFont
def b(x,y,w,h,r):return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}"/>'
def p(d):return f'<path d="{d}"/>'
def svg(n,c,s):return f'<svg xmlns="http://www.w3.org/2000/svg" width="{n}" height="{n}" viewBox="0 0 {n} {n}"><g fill="#{c}">{s}</g></svg>\n'
names=[]
def make(name,bg,layers,menu):
 names.append(name)
 root=Path(name); bundle=root/(name+'.icon'); assets=bundle/'Assets'; assets.mkdir(parents=True,exist_ok=True)
 (root/'background.svg').write_text(svg(1024,bg,b(0,0,1024,1024,0)))
 groups=[]
 for label,c,shape in layers:
  file=label+'.svg'; (assets/file).write_text(svg(1024,c,shape))
  groups.append({'name':label,'layers':[{'image-name':file,'name':label}],'lighting':'individual','specular':True,'translucency':{'enabled':True,'value':0.18}})
 color='extended-srgb:'+','.join(f'{int(bg[i:i+2],16)/255:.5f}' for i in (0,2,4))+',1.00000'
 doc={'fill':{'solid':color},'groups':groups[::-1],'supported-platforms':{'squares':'shared'}}
 (bundle/'icon.json').write_text(json.dumps(doc,indent=2)+'\n')
 for n in [16,18]:(root/f'Menu{n}Template.svg').write_text(svg(n,'000000',menu(n)))
make('Pace','E2E9E7',[
 ('Forecast','8DA9A8',b(485,404,357,216,108)),
 ('Used','203B46',b(182,404,376,216,108)),
 ('Now','40847F',b(451,274,86,476,43))],
 lambda n:b(1,n//2-2,6,4,1)+b(8,3,2,n-6,1)+b(11,n//2-2,n-12,4,1))
make('Orbit','192F40',[
 ('Reserve','739395',p('M708 708 A277 277 0 0 0 708 316 L631 393 A168 168 0 0 1 631 631Z')),
 ('Elapsed','E0EAE6',p('M316 708 A277 277 0 1 1 708 316 L631 393 A168 168 0 1 0 393 631Z')),
 ('Pointer','80C4B9',p('M457 457 Q480 434 520 425 L741 366 Q780 355 759 392 L590 575 A100 100 0 1 1 457 457Z'))],
 lambda n:f'<g transform="translate({n//2} {n//2})">'+p('M-5 5 A7 7 0 1 1 5 5 L3 3 A4.25 4.25 0 1 0 -3 3Z M-1 -1 L4 -3 L1 1 A1.42 1.42 0 1 1 -1 -1Z')+'</g>')
make('Cadence','ECE7DF',[
 ('Echo','A4907A',b(192,409,94,206,47)+b(738,409,94,206,47)),
 ('Beat','353940',b(328,228,116,466,58)+b(580,330,116,466,58)),
 ('Interval','AD654D',b(469,367,86,290,43))],
 lambda n:''.join(b(n//2+x-1,n//2+y,2,h,1) for x,y,h in [(-6,-2,4),(-3,-6,10),(0,-3,6),(3,-4,10),(6,-2,4)]))
make('Fold','303849',[
 ('Rise','93AACC',p('M405 712 L625 274 Q637 250 665 250 H830 L567 754 Q552 780 520 780 H453Z')),
 ('Fall','F1F0E9',p('M194 250 H361 Q387 250 401 278 L589 648 L537 751 Q522 780 490 780 H477 Q455 780 440 750Z'))],
 lambda n:p(f'M1 3H4L{n//2} {n-6}L{n-4} 3H{n-1}L{n//2+1} {n-3}H{n//2-1}Z'))
def icon_composer_tool():
 # Icon Composer ships inside Xcode; find it through the selected developer
 # directory (`xcode-select -p`, e.g. <Xcode>.app/Contents/Developer) rather
 # than assuming where Xcode is installed.
 try:
  developer=subprocess.run(['xcode-select','-p'],capture_output=True,text=True,check=True).stdout.strip()
 except (OSError,subprocess.CalledProcessError) as error:
  sys.exit(f'xcode-select -p failed ({error}). Install Xcode 26 or newer and select it with xcode-select -s.')
 tool=Path(developer).parent/'Applications/Icon Composer.app/Contents/Executables/ictool'
 if not tool.is_file():
  sys.exit(f'Icon Composer\'s ictool not found at {tool}. xcode-select -p points at {developer}; select a full Xcode 26 or newer (not the Command Line Tools) with xcode-select -s.')
 return str(tool)
ic=icon_composer_tool()
looks=['Default','Dark','ClearLight','TintedDark']
# exports.log is a local run log (ignored by git): every command, its output and exit code.
with open('exports.log','w') as log:
 for name in names:
  for platform,r,n in [('macOS',x,1024) for x in looks]+[('macOS','Default',x) for x in (16,32,128,512)]+[('iOS','Default',1024)]:
   out=f'{name}/'+('iOS' if platform=='iOS' else r if n==1024 else str(n))+'.png'
   args=[ic,f'{name}/{name}.icon','--export-image','--output-file',out,'--platform',platform,'--rendition',r,'--width',str(n),'--height',str(n),'--scale','1','--design-generation','26']
   if r.startswith('Tinted'):args+=['--tint-color','0.54','--tint-strength','0.65']
   result=subprocess.run(args,capture_output=True,text=True)
   print(shlex.join(args),result.stdout,result.stderr,'exit',result.returncode,file=log,flush=True,sep='\n')
   if result.returncode:sys.exit(result.stdout+result.stderr)
   im=Image.open(out); assert im.size==(n,n) and im.getbbox() and im.convert('L').getextrema()[0]!=im.convert('L').getextrema()[1]
   print(out,flush=True)

