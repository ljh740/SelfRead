#include <metal_stdlib>
using namespace metal;
constant float PI=3.14159265;
float h1(float2 p){p=fract(p*float2(123.34,456.21));p+=dot(p,p+45.32);return fract(p.x*p.y);}
float ns(float2 p){float2 i=floor(p),f=fract(p);f=f*f*f*(f*(f*6-15)+10);return mix(mix(h1(i),h1(i+float2(1,0)),f.x),mix(h1(i+float2(0,1)),h1(i+1),f.x),f.y);}
float fbm(float2 p,int o){float a=.5,s=0;for(int i=0;i<o;i++){s+=a*ns(p);p=p*2.03+17.3;a*=.5;}return s;}
float3 grad(float t,float3 a,float3 b,float3 c,float3 d){t=clamp(t,0.,1.)*3;return t<1?mix(a,b,smoothstep(0.,1.,t)):t<2?mix(b,c,smoothstep(0.,1.,t-1)):mix(c,d,smoothstep(0.,1.,t-2));}
// 暮色群山（线性光）
float3 dusk(float2 u){
 float3 c=grad((u.y+.25)/1.35,float3(1,.50,.16),float3(.95,.16,.14),float3(.28,.03,.26),float3(.025,.012,.11));
 float2 s=u-float2(.12,.16);float r=length(s);
 c+=float3(1,.35,.08)*.55*exp(-3.2*r);
 c=mix(c,mix(float3(1.5,.55,.16),float3(1.9,1.35,.62),smoothstep(-.3,.3,s.y)),smoothstep(.302,.296,r));
 float3 cs[5]={float3(.86,.20,.17),float3(.52,.075,.17),float3(.24,.03,.17),float3(.085,.014,.11),float3(.018,.006,.045)};
 float by[5]={-.10,-.24,-.42,-.62,-.84};
 for(int i=0;i<5;i++){float k=i;float x=u.x*(1.15-.08*k)+k*3.7;
  float y=by[i]+.20*sin(x*1.7+k*2.1)+.09*sin(x*3.6+k)+.07*(fbm(float2(x*2.6,k*9),4)-.5)*(1.6-.2*k);
  float m=smoothstep(.003,-.003,u.y-y);float dep=y-u.y;
  float3 b=cs[i]*(1.12-.1*k);b=mix(b,(i<4?cs[max(i-1,0)]:cs[3])*1.05,smoothstep(.06,.5,dep)*.7);
  b+=float3(1,.42,.12)*(.5-.09*k)*exp(-dep*42)*exp(-2.2*abs(u.x-.12));
  c=mix(c,b,m);}
 return c;}
float crest(float t){t=fract(t);float a=.68;return t<a?pow(t/a,1.5):pow(1-(t-a)/(1-a),1.25);}
float dh(float2 p){float w=p.y*.42+.34*sin(p.x*.75+.6)+.16*sin(p.x*1.6+p.y*.35);return 1.0*crest(w+.18)*(.75+.25*sin(p.x*.5+1.))+.25*sin(p.x*.4+p.y*.3);}
float3 dunes(float2 u){
 float3 c=grad((u.y+.35)/1.35,float3(.95,.26,.10),float3(.42,.04,.17),float3(.075,.012,.13),float3(.010,.006,.045));
 float2 s=u-float2(-.24,.26);float r=length(s);c+=float3(1,.28,.08)*.45*exp(-3.6*r);
 c=mix(c,mix(float3(1.5,.42,.10),float3(1.9,1.2,.5),smoothstep(-.3,.3,s.y)),smoothstep(.303,.297,r));
 // 远处的沙丘
 float y0=-.16+.09*sin(u.x*2.3+2.4);float m0=smoothstep(.003,-.003,u.y-y0);c=mix(c,mix(float3(.50,.075,.12),float3(.13,.02,.12),smoothstep(0.,.35,y0-u.y)),m0);
 // 主沙丘轮廓
 float2 pk=float2(.22,.20);float dx=u.x-pk.x;float ys=pk.y-(dx<0?.62*pow(-dx,1.25):.50*pow(dx,1.12))+.0;
 float m=smoothstep(.003,-.003,u.y-ys);
 float q=clamp((pk.y-u.y)/1.2,0.,1.);float xc=pk.x-.46*pow(q,.75)*sin(q*5.6+.15)-.10*q;
 float e=u.x-xc;float lit=smoothstep(.004,-.004,e);
 float d1=max(-e,0.),d2=max(e,0.);
 float rp=sin((u.y*1.25+.32*sin(u.x*3.2+.6)+.12*u.x)*88)*smoothstep(.02,.25,d1)*smoothstep(0.,.35,q);
 float3 L=mix(float3(1.55,.56,.15),float3(.62,.075,.10),smoothstep(0.,.85,d1))*(1.+.075*rp)*mix(1.,.62,q);
 float3 S=mix(float3(.045,.008,.055),float3(.15,.020,.115),smoothstep(0.,.75,d2))*mix(1.1,.65,q);
 float3 k=mix(S,L,lit);k+=float3(1.2,.55,.2)*.35*exp(-abs(e)*70)*lit;
 return mix(c,k,m);}
float3 orb(float2 u){
 float3 c=mix(float3(.028,.026,.05),float3(.004,.004,.01),smoothstep(-.2,1.3,length(u-float2(-.3,.6))));
 float2 o=float2(0,.04);float2 q=(u-o);float R=.70;float r=length(q)/R;
 // 桌面反光
 c+=float3(1,.28,.08)*.5*exp(-pow(length((u-float2(.02,-.80))*float2(1.25,5.2)),1.5)*2.2);
 if(r<1.012){float z=sqrt(max(1-r*r,0.));float3 N=float3(q/R,z);float k=1/(1+.0*z);
  float3 g;for(int i=0;i<3;i++){float ca=1+(i-1)*.022*r*r;float2 w=q/R*(.86+.62*pow(r,5.))*ca*k;w.y=min(w.y-.02,.93);g[i]=dusk(w)[i];}
  g*=mix(1.15,.34,smoothstep(.74,1.,r));g+=float3(.30,.26,.42)*smoothstep(.955,.995,r)*.8;
  float fr=pow(1-z,3.2);
  g+=float3(.55,.65,1)*fr*.55*smoothstep(-.2,1.,dot(N.xy,normalize(float2(-.6,1))));
  g+=float3(1.2,.42,.14)*fr*.9*smoothstep(.1,1.,dot(N.xy,normalize(float2(.35,-1))));
  // 柔光箱高光
  float2 a=float2(atan2(q.y,q.x),r);float w=smoothstep(.55,.0,abs(a.x-2.2))*smoothstep(.045,.015,abs(r-.86));g+=w*1.25;
  g+=.5*smoothstep(.22,.0,abs(a.x+.75))*smoothstep(.022,.006,abs(r-.905));
  g+=.10*smoothstep(.02,.5,N.y)*smoothstep(.95,.5,length((q/R-float2(-.1,.42))*float2(1.05,1.75)));
  c=mix(c,g,smoothstep(1.006,.994,r));}
 return c;}
float3 eclipse(float2 u){
 float hz=-.38;bool sea=u.y<hz;float2 v=u;float dep=0;
 if(sea){dep=(hz-u.y);float w=(ns(float2(u.x*5/(dep+.12),dep*70/(dep+.35)))-.5);float w2=ns(float2(u.x*16/(dep+.15),dep*150/(dep+.5)))-.5;v.y=2*hz-u.y+w*.16*(.35+dep*2.);v.x+=w*.13*(.3+dep*2)+w2*.04;v.y=hz+(v.y-hz)*1.15;}
 float2 q=v-float2(0,.2);float r=length(q),a=atan2(q.y,q.x);float R=.44;
 float3 c=mix(float3(.055,.012,.05),float3(.006,.006,.028),smoothstep(-.4,.8,v.y));
 float d=max(r-R,0.);float ray=.78+.5*(fbm(float2(cos(a),sin(a))*3.2+4,3)-.45);
 float low=.55+.75*smoothstep(.9,-1.,q.y/r);
 float3 g=float3(1.9,.95,.42)*exp(-d*30)*1.25+float3(1.5,.32,.10)*exp(-d*8.5)*.85*ray+float3(.72,.06,.24)*exp(-d*3.2)*.5*ray;
 float ins=smoothstep(R+.004,R-.004,r);c+=g*low*(1-ins);
 c=mix(c,float3(.006,.004,.012)+float3(.5,.10,.05)*.16*smoothstep(.75,1.,r/R)*low,ins);
 float2 dp=q-R*float2(cos(-1.02),sin(-1.02));float dl=length(dp);c+=float3(2,1.35,.8)*(.010/(dl*dl+.0045))*.42;
 if(sea){float2 z=float2(u.x*3.2/(dep+.16),9.*log(dep+.05));float n=ns(z*float2(1.,2.2))*.6+ns(z*float2(2.3,4.6)+9)*.4;
  float wd=.30+dep*.42;float col=exp(-pow(u.x/wd,2.));float gl=smoothstep(.50-.10*col,.74,n)*col;float fade=mix(1.,.45,smoothstep(0.,.6,dep));
  c=mix(float3(.075,.014,.045),float3(.008,.005,.020),smoothstep(0.,.42,dep))*(.7+.6*n);
  c+=mix(float3(1.8,.70,.30),float3(1.1,.16,.16),smoothstep(0.,.55,dep))*gl*fade*1.15+float3(1,.24,.12)*.13*col*fade;}
 else c+=float3(1,.3,.12)*.22*exp(-(u.y-hz)*22)*exp(-1.8*u.x*u.x);
 return c;}
float rr(float2 p,float2 b,float r){float2 q=abs(p)-b+r;return length(max(q,0.))+min(max(q.x,q.y),0.)-r;}
float3 sunbg(float2 u,float blur){float3 c=mix(float3(.012,.010,.030),float3(.045,.010,.045),smoothstep(.8,-1.,u.y));
 float2 q=u-float2(0,.12);float r=length(q);float3 s=grad((q.y+.5)/1.,float3(.75,.03,.30),float3(1.35,.13,.12),float3(1.7,.52,.10),float3(1.9,1.15,.42));
 c+=float3(1,.18,.12)*.30*exp(-3.2*max(r-.46,0.));return mix(c,s,smoothstep(.5+blur,.5-blur,r));}
float3 reed(float2 u){
 float3 c=sunbg(u,.004);
 float2 pc=float2(0,-.27);float2 b=float2(.70,.40);float d=rr(u-pc,b,.13);
 c*=mix(.55,1.,smoothstep(0.,.10,d));
 if(d<.004){float n=9;float w=2*b.x/n;float f=fract((u.x-pc.x+b.x)/w)*2-1;float3 g=0;
  for(int i=0;i<3;i++){float k=.085+(i-1)*.010;float2 v=u;v.x-=f*k;v.y+=.02*f*f;g[i]=.5*sunbg(v,.13)[i]+.25*(sunbg(v+float2(0,.10),.16)[i]+sunbg(v-float2(0,.10),.16)[i]);}
  g*=.80+.22*(1-f*f);g+=float3(.075,.055,.10)*.55;
  float hl=smoothstep(.16,.0,abs(f+.62));g+=(float3(.9,.8,1)*.10+g*.38)*hl;g*=1-.42*smoothstep(.78,1.,f);
  float2 e=float2(.002,0);float2 nn=normalize(float2(rr(u+e.xy-pc,b,.13)-d,rr(u+e.yx-pc,b,.13)-d)+1e-6);
  float ed=smoothstep(-.020,-.004,d);float l=.25+1.1*pow(max(dot(nn,normalize(float2(-.5,1))),0.),2.)+.5*pow(max(dot(nn,normalize(float2(.5,-1))),0.),3.);
  g+=float3(1,.86,.86)*ed*l*.55;c=mix(c,g,smoothstep(.003,-.003,d));}
 return c;}
float mt(float x){return -.30+.20*exp(-pow((x+.38)*2.6,2.))+.36*exp(-pow((x-.30)*2.3,2.))+.10*(fbm(float2(x*4.+3,2),5)-.5)+.05*(fbm(float2(x*13,7),3)-.5);}
float3 aur(float2 u){float3 c=mix(float3(.008,.035,.075),float3(.004,.006,.030),smoothstep(-.3,.9,u.y));
 float2 g=floor(u*34),f=fract(u*34)-.5;float s=h1(g+3);c+=step(.955,s)*smoothstep(.13,.0,length(f-(float2(h1(g),h1(g+9))-.5)*.5))*.8;
 for(int i=0;i<3;i++){float k=i;float x=u.x;float base=-.34+.27*k+(k<.5?.08:.17)*sin(x*1.9+k*1.7+.4)+.06*sin(x*4.3+k*2.3);float d=u.y-base;
  float st=.55+.75*fbm(float2(x*(15+4*k)+k*20+d*.6,k*3+d*.5),4);float H=.34+.22*ns(float2(x*2.4+k*5,1));
  float a=smoothstep(-.11,.07,d)*exp(-max(d,0.)/H*2.1)*st;
  float3 h=grad(d/.85,float3(.10,1.,.50),float3(.03,.75,.62),float3(.20,.16,.85),float3(.60,.05,.60));c+=h*a*(.98-.25*k);}
 return c;}
float3 aurora(float2 u){float hz=-.36;bool sea=u.y<hz;float2 v=u;float dep=hz-u.y;
 if(sea){float w=ns(float2(u.x*6/(dep+.2),dep*60/(dep+.4)))-.5;v.y=2*hz-u.y+w*.05;v.x+=w*.03;}
 float3 c=aur(v);float y=mt(v.x);float m=smoothstep(.003,-.003,v.y-y);
 float3 r=float3(.004,.010,.022)+float3(.02,.22,.17)*.5*exp(-(y-v.y)*30);c=mix(c,r,m);
 if(sea)c=c*mix(.62,.30,smoothstep(0.,.6,dep))+float3(.002,.008,.014);
 c+=float3(.05,.5,.38)*.16*exp(-abs(u.y-hz)*60);return c;}
kernel void icon(texture2d<float,access::write> o[[texture(0)]],constant int&id[[buffer(0)]],uint2 g[[thread_position_in_grid]]){
 float3 s=0;const int A=4;for(int i=0;i<A;i++)for(int j=0;j<A;j++){float2 u=(float2(g)+(float2(i,j)+.5)/A)/1024.*2-1;u.y=-u.y;float3 c;
  switch(id){case 0:c=dusk(u);break;case 1:c=dunes(u);break;case 2:c=orb(u);break;case 3:c=eclipse(u);break;case 4:c=reed(u);break;default:c=aurora(u);}
  c=max(c,0.);c=(c*(1+c*.18))/(1+c*.42)*1.2;float3 k=pow(clamp(c,0.,1.),1/2.2);k=mix(k,k*k*(3-2*k),.62);float l=dot(k,float3(.3,.59,.11));s+=clamp(mix(float3(l),k,1.14),0.,1.);}
 s/=A*A;s+=(h1(float2(g)*.731)-.5)/160;o.write(float4(s,1),g);}
