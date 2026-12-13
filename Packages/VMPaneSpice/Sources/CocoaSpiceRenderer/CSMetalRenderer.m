//
// Copyright © 2022 osy. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

@import simd;
@import MetalKit;

#import "CSMetalRenderer.h"
#import "CSShadersSource.h"
#import "CSRenderSource.h"
#import "CSRenderer.h"

// Header shared between C code here, which executes Metal API commands, and .metal files, which
//   uses these types as inputs to the shaders
#import "CSShaderTypes.h"

NS_ASSUME_NONNULL_BEGIN

/// Helper class to retain fields from a renderer source
@interface _CSRendererSourceData : NSObject<CSRenderSource>

@property (nonatomic, readonly) CGPoint offset;
@property (nonatomic, readonly) id<MTLBuffer> vertices;
@property (nonatomic, readonly) NSUInteger numVertices;
@property (nonatomic, readonly) id<MTLTexture> texture;
@property (nonatomic, readonly) BOOL hasAlpha;
@property (nonatomic, readonly) BOOL isInverted;
@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, strong, readonly) _CSRendererSourceData *cursorSource;

- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithRenderSource:(id<CSRenderSource>)renderSource device:(id<MTLDevice>)device;
- (nullable instancetype)initWithRenderSource:(id<CSRenderSource>)renderSource atOffset:(CGPoint)offset device:(id<MTLDevice>)device NS_DESIGNATED_INITIALIZER;

@end

NS_ASSUME_NONNULL_END

@implementation _CSRendererSourceData

/// Retain a copy of the render source data
/// - Parameter renderSource: Render source to read from
- (nullable instancetype)initWithRenderSource:(id<CSRenderSource>)renderSource {
    return [self initWithRenderSource:renderSource atOffset:CGPointZero];
}

/// Retain a copy of the render source data
/// - Parameters:
///   - renderSource: Render source to read from
///   - offset: Offset to add to `viewportOrigin`, can be zero
- (nullable instancetype)initWithRenderSource:(id<CSRenderSource>)renderSource atOffset:(CGPoint)offset {
    id<CSRenderSource> cursorSource = renderSource.cursorSource;
    if (self = [super init]) {
        _offset = CGPointMake(renderSource.offset.x +
                              offset.x,
                              renderSource.offset.y +
                              offset.y);
        _vertices = renderSource.vertices;
        _numVertices = renderSource.numVertices;
        _texture = renderSource.texture;
        _hasAlpha = renderSource.hasAlpha;
        _isInverted = renderSource.isInverted;
        _isVisible = renderSource.isVisible;
        if (!_vertices || !_texture) {
            return nil;
        }
        if (cursorSource) {
            _cursorSource = [[_CSRendererSourceData alloc] initWithRenderSource:cursorSource
                                                                       atOffset:renderSource.offset];
        }
    }
    return self;
}

@end

@interface CSMetalRenderer ()

// Thses must only be accessed by main thread
@property (nonatomic, nullable) const _CSRendererSourceData *renderSourceData;
@property (nonatomic, assign) vector_uint2 renderViewportSize;
@property (nonatomic) id<MTLSamplerState> renderSampler;
@property (nonatomic) CGPoint renderViewportOrigin;
@property (nonatomic) CGFloat renderViewportScale;
@property (nonatomic) BOOL renderNeedsUpdate;
@property (nonatomic, readonly) NSMutableArray<completionCallback_t> *renderCompletions;

@end

// Main class performing the rendering
@implementation CSMetalRenderer
{
    // The device (aka GPU) we're using to render
    id<MTLDevice> _device;

    // Our render pipeline composed of our vertex and fragment shaders in the .metal shader file
    id<MTLRenderPipelineState> _pipelineState;

    // The command Queue from which we'll obtain command buffers
    id<MTLCommandQueue> _commandQueue;

    // VMPane: the view, to ask an on-demand view (enableSetNeedsDisplay) for a draw
    __weak MTKView *_view;

    // VMPane: the last frame drawn, for a view that keeps parts of it (drawRects)
    id<MTLTexture> _frame;
}

@synthesize device = _device;
@synthesize commandQueue = _commandQueue;
@synthesize viewportOrigin = _viewportOrigin;
@synthesize viewportScale = _viewportScale;

/// Initialize with the MetalKit view from which we'll obtain our Metal device
- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)mtkView
{
    return [self initWithMetalKitView:mtkView commandQueue:nil];
}

- (nonnull instancetype)initWithMetalKitView:(nonnull MTKView *)mtkView commandQueue:(nullable id<MTLCommandQueue>)commandQueue
{
    self = [super init];
    if(self)
    {
        NSError *error = NULL;
        
        _device = mtkView.device;
        _view = mtkView;
        [self _setViewportCGSize:mtkView.drawableSize];
        _renderCompletions = [NSMutableArray array];
        _viewportScale = 1.0f;
        _renderViewportScale = 1.0f;

        /// Create our render pipeline
        
        // VMPane: compile the shaders from their embedded source (CSShadersSource.h, generated from
        // CSShaders.metal) instead of a metallib in a resource bundle, which only Xcode builds.
        id<MTLLibrary> defaultLibrary = [_device newLibraryWithSource:@(CSShadersSource) options:nil error:&error];
        NSAssert(defaultLibrary, @"Failed to compile the shaders: %@", error);

        // Load the vertex function from the library
        id<MTLFunction> vertexFunction = [defaultLibrary newFunctionWithName:@"vertexShader"];

        // Load the fragment function from the library
        id<MTLFunction> fragmentFunction = [defaultLibrary newFunctionWithName:@"samplingShader"];

        // Set up a descriptor for creating a pipeline state object
        MTLRenderPipelineDescriptor *pipelineStateDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
        pipelineStateDescriptor.label = @"Renderer Pipeline";
        pipelineStateDescriptor.vertexFunction = vertexFunction;
        pipelineStateDescriptor.fragmentFunction = fragmentFunction;
        pipelineStateDescriptor.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat;
        pipelineStateDescriptor.colorAttachments[0].blendingEnabled = YES;
        pipelineStateDescriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        pipelineStateDescriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        pipelineStateDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        pipelineStateDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pipelineStateDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pipelineStateDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        pipelineStateDescriptor.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat;
        pipelineStateDescriptor.vertexBuffers[CSRenderVertexInputIndexVertices].mutability = MTLMutabilityImmutable;

        _pipelineState = [_device newRenderPipelineStateWithDescriptor:pipelineStateDescriptor
                                                                 error:&error];
        NSAssert(_pipelineState, @"Failed to create pipeline state to render to texture: %@", error);

        // Create the command queue (VMPane: or share the one given)
        _commandQueue = commandQueue ?: [_device newCommandQueue];

        // Sampler
        [self _initializeUpscaler:MTLSamplerMinMagFilterLinear downscaler:MTLSamplerMinMagFilterLinear];
    }

    return self;
}

- (void)_initializeUpscaler:(MTLSamplerMinMagFilter)upscaler downscaler:(MTLSamplerMinMagFilter)downscaler {
    MTLSamplerDescriptor *samplerDescriptor = [MTLSamplerDescriptor new];
    samplerDescriptor.minFilter = downscaler;
    samplerDescriptor.magFilter = upscaler;

    _renderSampler = [_device newSamplerStateWithDescriptor:samplerDescriptor];
}

/// Scalers from VM settings
- (void)changeUpscaler:(MTLSamplerMinMagFilter)upscaler downscaler:(MTLSamplerMinMagFilter)downscaler {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self _initializeUpscaler:upscaler downscaler:downscaler];
    });
}

- (void)_setViewportCGSize:(CGSize)size {
    vector_uint2 viewportSize;

    viewportSize.x = size.width;
    viewportSize.y = size.height;
    _renderViewportSize = viewportSize;
}

/// Called whenever view changes orientation or is resized
- (void)mtkView:(nonnull MTKView *)view drawableSizeWillChange:(CGSize)size {
    // Save the size of the drawable as we'll pass these
    //   values to our vertex shader when we draw
    [self _setViewportCGSize:size];
}

- (void)setViewportOrigin:(CGPoint)viewportOrigin {
    if (!CGPointEqualToPoint(_viewportOrigin, viewportOrigin)) {
        _viewportOrigin = viewportOrigin;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.renderViewportOrigin = viewportOrigin;
            [self _setNeedsUpdate];
        });
    }
}

- (void)setViewportScale:(CGFloat)viewportScale {
    if (_viewportScale != viewportScale) {
        _viewportScale = viewportScale;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.renderViewportScale = viewportScale;
            [self _setNeedsUpdate];
        });
    }
}

- (void)setDrawRects:(NSArray<NSValue *> *)drawRects {
    if (drawRects == _drawRects || [drawRects isEqualToArray:_drawRects]) {
        return;
    }
    _drawRects = [drawRects copy];
    if (!drawRects) {
        _frame = nil;
    }
    if (self.renderSourceData) {
        [self _setNeedsUpdate];
    }
}

/// VMPane: marks the frame stale, and asks a view that draws only on demand for a draw. Must be called from main thread
- (void)_setNeedsUpdate {
    self.renderNeedsUpdate = YES;
    MTKView *view = _view;
    if (view.enableSetNeedsDisplay) {
        view.needsDisplay = YES;
    }
}

/// Must be called from main thread
- (void)_addDrawCompletion:(completionCallback_t)completion {
    [self.renderCompletions addObject:completion];
}

/// Must be called from main thread
- (void)_completeDraw {
    for (completionCallback_t completion in _renderCompletions) {
        completion();
    }
    [self.renderCompletions removeAllObjects];
}

/// Create a translation+scale matrix
static matrix_float4x4 matrix_scale_translate(CGFloat scale, CGPoint translate)
{
    matrix_float4x4 m = {
        .columns[0] = {
            scale,
            0,
            0,
            0
        },
        .columns[1] = {
            0,
            scale,
            0,
            0
        },
        .columns[2] = {
            0,
            0,
            1,
            0
        },
        .columns[3] = {
            translate.x,
            -translate.y, // y flipped
            0,
            1
        }
        
    };
    return m;
}

/// Called whenever the view needs to render a frame
- (void)drawInMTKView:(nonnull MTKView *)view
{
    // Obtain a renderPassDescriptor generated from the view's drawable textures
    MTLRenderPassDescriptor *renderPassDescriptor = view.currentRenderPassDescriptor;
    id<CAMetalDrawable> currentDrawable = view.currentDrawable;

    if (renderPassDescriptor == nil || currentDrawable == nil) {
        return;
    }

    const _CSRendererSourceData *sourceData = self.renderSourceData;

    if (!self.renderNeedsUpdate || !sourceData.isVisible) {
        [self _completeDraw];
        return;
    }

    // Consume the flag: every content change re-sets it via
    // invalidateRenderSource:, so without this the view keeps re-rendering
    // an unchanged frame on every vsync forever.
    self.renderNeedsUpdate = NO;

    // synchronize with rendererQueue in order to access currentCommandBuffer
    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    commandBuffer.label = @"Draw Frame";

    NSArray<NSValue *> *drawRects = self.drawRects;
    if (drawRects) {
        // VMPane: draw the parts that change into the kept frame, then show the whole frame.
        id<MTLTexture> target = currentDrawable.texture;
        BOOL fresh = NO;
        if (!_frame || _frame.width != target.width || _frame.height != target.height ||
            _frame.pixelFormat != target.pixelFormat) {
            MTLTextureDescriptor *descriptor =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
                                                                   width:target.width
                                                                  height:target.height
                                                               mipmapped:NO];
            descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            descriptor.storageMode = MTLStorageModePrivate;
            _frame = [_device newTextureWithDescriptor:descriptor];
            _frame.label = @"Kept Frame";
            fresh = YES;
        }
        MTLRenderPassDescriptor *framePass = [MTLRenderPassDescriptor renderPassDescriptor];
        framePass.colorAttachments[0].texture = _frame;
        framePass.colorAttachments[0].clearColor = renderPassDescriptor.colorAttachments[0].clearColor;
        framePass.colorAttachments[0].loadAction = fresh ? MTLLoadActionClear : MTLLoadActionLoad;
        framePass.colorAttachments[0].storeAction = MTLStoreActionStore;
        [self _renderCommand:commandBuffer
                  drawSource:sourceData
              viewportOrigin:self.renderViewportOrigin
               viewportScale:self.renderViewportScale
                viewportSize:self.renderViewportSize
                     sampler:self.renderSampler
        renderPassDescriptor:framePass
                   drawRects:fresh ? nil : drawRects];
        id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
        blit.label = @"Show Kept Frame";
        [blit copyFromTexture:_frame toTexture:target];
        [blit endEncoding];
    } else {
        [self _renderCommand:commandBuffer
                  drawSource:sourceData
              viewportOrigin:self.renderViewportOrigin
               viewportScale:self.renderViewportScale
                viewportSize:self.renderViewportSize
                     sampler:self.renderSampler
        renderPassDescriptor:renderPassDescriptor
                   drawRects:nil];
    }

    [commandBuffer presentDrawable:currentDrawable];

    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> commandBuffer) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _completeDraw];
        });
    }];

    // Finalize rendering here & push the command buffer to the GPU
    [commandBuffer commit];
}

- (void)renderSouce:(id<CSRenderSource>)renderSource
         copyBuffer:(id<MTLBuffer>)sourceBuffer
             region:(MTLRegion)region
       sourceOffset:(NSUInteger)sourceOffset
  sourceBytesPerRow:(NSUInteger)sourceBytesPerRow
         completion:(nullable completionCallback_t)completion {

    _CSRendererSourceData *sourceData = [[_CSRendererSourceData alloc] initWithRenderSource:renderSource];

    if (!sourceData) {
        if (completion) {
            completion();
        }
        return;
    }

    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    commandBuffer.label = @"Blit Command Buffer";
    id<MTLBlitCommandEncoder> blitEncoder = [commandBuffer blitCommandEncoder];
    blitEncoder.label = @"Renderer Canvas Updates";

    [blitEncoder copyFromBuffer:sourceBuffer
                   sourceOffset:sourceOffset
              sourceBytesPerRow:sourceBytesPerRow
            sourceBytesPerImage:0
                     sourceSize:region.size
                      toTexture:sourceData.texture
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:region.origin];

    [blitEncoder endEncoding];

    [commandBuffer commit];

    dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) {
            [self _addDrawCompletion:completion];
        }
        self.renderSourceData = sourceData;
        [self _setNeedsUpdate];
    });
}

- (void)invalidateRenderSource:(id<CSRenderSource>)renderSource
                withCompletion:(nullable completionCallback_t)completion {
    _CSRendererSourceData *sourceData = [[_CSRendererSourceData alloc] initWithRenderSource:renderSource];
    if (!sourceData || !sourceData.isVisible) {
        if (completion) {
            completion();
        }
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) {
            [self _addDrawCompletion:completion];
        }
        self.renderSourceData = sourceData;
        [self _setNeedsUpdate];
    });
}

- (void)disableRender {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.renderSourceData = nil;
        self.renderNeedsUpdate = NO;
        // VMPane: the display waits for every renderer's draws before it copies the next frame; a renderer removed
        // before its view drew again (its window closed) would hold it forever.
        [self _completeDraw];
    });
}

- (BOOL)_renderCommand:(id<MTLCommandBuffer>)commandBuffer
            drawSource:(id<CSRenderSource>)source
        viewportOrigin:(CGPoint)viewportOrigin
         viewportScale:(CGFloat)viewportScale
          viewportSize:(vector_uint2)viewportSize
               sampler:(id<MTLSamplerState>)sampler
  renderPassDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
             drawRects:(nullable NSArray<NSValue *> *)drawRects {
    id<MTLRenderCommandEncoder> renderEncoder =
        [commandBuffer renderCommandEncoderWithDescriptor:renderPassDescriptor];
    renderEncoder.label = @"View Presentation";

    [renderEncoder setRenderPipelineState:_pipelineState];

    NSAssert(source.isVisible, @"Screen should be visible at this point!");

    // VMPane: only the parts asked for (each its own scissored draw), or the whole target
    id<MTLTexture> target = renderPassDescriptor.colorAttachments[0].texture;
    NSArray<NSValue *> *parts = drawRects ?: @[[NSValue valueWithRect:CGRectMake(0, 0, target.width, target.height)]];
    for (NSValue *part in parts) {
        CGRect rect = CGRectIntersection(CGRectIntegral(part.rectValue), CGRectMake(0, 0, target.width, target.height));
        if (CGRectIsNull(rect) || CGRectIsEmpty(rect)) {
            continue;
        }
        MTLScissorRect scissor = {(NSUInteger)rect.origin.x, (NSUInteger)rect.origin.y, (NSUInteger)rect.size.width,
                                  (NSUInteger)rect.size.height};
        [renderEncoder setScissorRect:scissor];
        [self _renderEncoder:renderEncoder drawSource:source viewportOrigin:viewportOrigin viewportScale:viewportScale
                viewportSize:viewportSize sampler:sampler];
    }

    [renderEncoder endEncoding];
    return YES;
}

- (void)_renderEncoder:(id<MTLRenderCommandEncoder>)renderEncoder
            drawSource:(id<CSRenderSource>)source
        viewportOrigin:(CGPoint)viewportOrigin
         viewportScale:(CGFloat)viewportScale
          viewportSize:(vector_uint2)viewportSize
               sampler:(id<MTLSamplerState>)sampler {

    CGPoint origin = CGPointMake(viewportOrigin.x + source.offset.x * viewportScale,
                                 viewportOrigin.y + source.offset.y * viewportScale);

    [self _renderEncoder:renderEncoder
            drawAtOrigin:origin
                   scale:viewportScale
                vertices:source.vertices
            numVerticies:source.numVertices
                hasAlpha:source.hasAlpha
              isInverted:source.isInverted
                 texture:source.texture
            viewportSize:viewportSize
                 sampler:sampler];

    // Draw cursor
    if (source.cursorSource.isVisible) {
        CGPoint cursorOrigin = CGPointMake(viewportOrigin.x + (source.offset.x + source.cursorSource.offset.x) * viewportScale,
                                           viewportOrigin.y + (source.offset.y + source.cursorSource.offset.y) * viewportScale);
        // Next render the cursor
        [self _renderEncoder:renderEncoder
                drawAtOrigin:cursorOrigin
                       scale:viewportScale
                    vertices:source.cursorSource.vertices
                numVerticies:source.cursorSource.numVertices
                    hasAlpha:source.cursorSource.hasAlpha
                  isInverted:source.cursorSource.isInverted
                     texture:source.cursorSource.texture
                viewportSize:viewportSize
                     sampler:sampler];
    }
}

- (void)_renderEncoder:(id<MTLRenderCommandEncoder>)renderEncoder
          drawAtOrigin:(CGPoint)origin
                 scale:(CGFloat)scale
              vertices:(id<MTLBuffer>)vertices
          numVerticies:(NSUInteger)numVerticies
              hasAlpha:(BOOL)hasAlpha
            isInverted:(BOOL)isInverted
               texture:(id<MTLTexture>)texture
          viewportSize:(vector_uint2)viewportSize
               sampler:(id<MTLSamplerState>)sampler {
    matrix_float4x4 transform = matrix_scale_translate(scale,
                                                       origin);

    [renderEncoder setVertexBuffer:vertices
                            offset:0
                          atIndex:CSRenderVertexInputIndexVertices];

    [renderEncoder setVertexBytes:&viewportSize
                           length:sizeof(viewportSize)
                          atIndex:CSRenderVertexInputIndexViewportSize];

    [renderEncoder setVertexBytes:&transform
                           length:sizeof(transform)
                          atIndex:CSRenderVertexInputIndexTransform];

    [renderEncoder setVertexBytes:&hasAlpha
                           length:sizeof(hasAlpha)
                          atIndex:CSRenderVertexInputIndexHasAlpha];
    
    // Set the texture object.  The CSRenderTextureIndexBaseColor enum value corresponds
    ///  to the 'colorMap' argument in our 'samplingShader' function because its
    //   texture attribute qualifier also uses CSRenderTextureIndexBaseColor for its index
    [renderEncoder setFragmentTexture:texture
                              atIndex:CSRenderTextureIndexBaseColor];
    
    [renderEncoder setFragmentSamplerState:sampler
                                   atIndex:CSRenderSamplerIndexTexture];
    
    [renderEncoder setFragmentBytes:&isInverted
                             length:sizeof(isInverted)
                            atIndex:CSRenderFragmentBufferIndexIsInverted];

    // Draw the vertices of our triangles
    [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangle
                      vertexStart:0
                      vertexCount:numVerticies];
}

@end
