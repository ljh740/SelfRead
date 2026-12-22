import Metal
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let d=MTLCreateSystemDefaultDevice()!
let lib=try! d.makeLibrary(source:String(contentsOfFile:"icon.metal",encoding:.utf8),options:nil)
let ps=try! d.makeComputePipelineState(function:lib.makeFunction(name:"icon")!)
let q=d.makeCommandQueue()!
let td=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.rgba8Unorm,width:1024,height:1024,mipmapped:false);td.usage=[.shaderWrite,.shaderRead];td.storageMode = .shared
for i in 0..<6{ var id=Int32(i);let t=d.makeTexture(descriptor:td)!
 let b=q.makeCommandBuffer()!,e=b.makeComputeCommandEncoder()!
 e.setComputePipelineState(ps);e.setTexture(t,index:0);e.setBytes(&id,length:4,index:0)
 e.dispatchThreads(MTLSize(width:1024,height:1024,depth:1),threadsPerThreadgroup:MTLSize(width:32,height:16,depth:1));e.endEncoding();b.commit();b.waitUntilCompleted()
 if let x=b.error{print(i,x)}
 var px=[UInt8](repeating:0,count:1024*1024*4);t.getBytes(&px,bytesPerRow:4096,from:MTLRegionMake2D(0,0,1024,1024),mipmapLevel:0)
 let c=CGContext(data:&px,width:1024,height:1024,bitsPerComponent:8,bytesPerRow:4096,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
 let w=CGImageDestinationCreateWithURL(URL(fileURLWithPath:"\(i+1).png") as CFURL,UTType.png.identifier as CFString,1,nil)!
 CGImageDestinationAddImage(w,c.makeImage()!,nil);CGImageDestinationFinalize(w)}
