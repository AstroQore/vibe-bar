from PIL import Image,ImageDraw,ImageFont
names=['Pace','Orbit','Cadence','Fold']
looks=['Default','Dark','ClearLight','TintedDark']
sheet=Image.new('RGB',(1560,1430),'#F4F5F3')
d=ImageDraw.Draw(sheet)
def label(x,y,t,size=22,c='#263A42',bold=False):
 font=ImageFont.truetype('/System/Library/Fonts/Supplemental/Arial'+(' Bold' if bold else '')+'.ttf',size)
 d.text((x,y),t,font=font,fill=c,anchor='lm')
label(60,74,'Vibe Bar',52,bold=True)
label(310,76,'App icon studies',33)
label(1205,76,'macOS    /    Liquid Glass 26',22)
for i,t in enumerate(['Default','Dark','Clear light','Tinted dark','Native pixels']):
 label(310+i*252,168,t,22,bold=True)
def paste(name,key,x,y,size):
 im=Image.open(f'{name}/{key}.png').convert('RGBA')
 if im.width!=size:im=im.resize((size,size),Image.Resampling.LANCZOS)
 sheet.paste(im,(x,y),im)
for i,name in enumerate(names):
 y=210+i*300
 d.line((60,y,1500,y),fill='#C9D2D1',width=2)
 label(60,y+78,'0'+str(i+1),20,'#567A79',True)
 label(60,y+135,name,38,bold=True)
 label(60,y+182,['Quota & time','Pace gauge','Session rhythm','Folded V'][i],22)
 for j,r in enumerate(looks):paste(name,r,310+252*j,y+46,208)
 paste(name,128,1320,y+46,128)
 for n,x in [(16,1320),(32,1400)]:
  paste(name,n,x,y+219-n//2,n)
  label(x,y+258,str(n),17)
sheet.save('contact-sheet.png')
sheet.resize((780,715),Image.Resampling.LANCZOS).save('overview.png')

