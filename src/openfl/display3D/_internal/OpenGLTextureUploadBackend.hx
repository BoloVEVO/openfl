package openfl.display3D._internal;

#if (cpp && (windows || mac || linux) && !android && !ios && !tvos && !winrt && !rpi && lime_shared_gl_context && lime_threads && lime_opengl && lime_cffi && !cppia && haxe_ver >= 4.3)
import haxe.io.Bytes;
import haxe.Int64;
import lime._internal.backend.native.NativeOpenGLRenderContext;
import lime.graphics.Image;
import lime.graphics.ImageBuffer;
import lime.graphics.RenderContext;
import lime.graphics.opengl.GLSharedContext;
import lime.graphics.opengl.GLSync;
import lime.ui.Window;
import lime.utils.UInt8Array;
import openfl.display.BitmapData;
import openfl.display3D.Context3D;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadBackendError;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadHandle;
import openfl.display3D.textures.RectangleTexture;
import openfl.display3D.textures.TextureBase;

/** OpenGL implementation of the asynchronous texture upload backend. **/
@:access(openfl.display3D.Context3D)
@:access(openfl.display.BitmapData)
@:access(openfl.display3D.textures.RectangleTexture)
@:access(openfl.display3D.textures.TextureBase)
@:noCompletion class OpenGLTextureUploadBackend implements TextureUploadBackend
{
	private var __context:Context3D;
	private var __shared:GLSharedContext;
	private var __gl:NativeOpenGLRenderContext;
	private var __useFences:Bool;

	public function new(context:Context3D, window:Window)
	{
		__context = context;
		__shared = GLSharedContext.create(window);
		if (__shared == null) throw "Could not create a shared OpenGL context";
		try
		{
			// Do not share Lime's binding state with the render thread.
			__gl = @:privateAccess new NativeOpenGLRenderContext();
			__useFences = __gl.version >= 3.2;
			if (!__useFences && __gl.version >= 3)
			{
				// Core profiles require indexed extension queries (GL_NUM_EXTENSIONS).
				var count = __gl.getInteger(0x821D);
				for (i in 0...count)
				{
					if (__gl.getStringi(__gl.EXTENSIONS, i) == "GL_ARB_sync")
					{
						__useFences = true;
						break;
					}
				}
			}
			else if (!__useFences)
			{
				var extensions = __gl.getSupportedExtensions();
				__useFences = extensions != null && extensions.indexOf("ARB_sync") >= 0;
			}
		}
		catch (error:Dynamic)
		{
			__shared.dispose();
			throw error;
		}
	}

	public function prepare(bitmap:BitmapData, image:Image):TextureUploadHandle
	{
		var previousTexture = bitmap.__texture;
		var previousContext = bitmap.__textureContext;
		if (__hasCurrentTexture(bitmap, image)) return new OpenGLTextureUploadHandle(null, previousTexture, previousContext);

		// Create the name in Lime's render context. Storage and pixels are
		// allocated on the worker.
		var texture = new RectangleTexture(__context, image.width, image.height, "bgra", false, false);
		if (texture.__textureID == null)
		{
			texture.dispose();
			throw "Could not create an OpenGL texture";
		}
		return new OpenGLTextureUploadHandle(texture, previousTexture, previousContext);
	}

	public function upload(image:Image, handle:TextureUploadHandle):Void
	{
		var upload:OpenGLTextureUploadHandle = cast handle;
		if (upload.texture == null) return;
		if (!__shared.makeCurrent()) throw "Could not make the upload OpenGL context current";
		var error:Dynamic = null;
		try
		{
			__uploadPixels(image, upload.texture);
			if (__useFences)
			{
				upload.fence = __gl.fenceSync(__gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
				var syncError = __gl.getError();
				if (syncError != __gl.NO_ERROR) throw 'Could not create the texture upload fence: $syncError';
				// A native build without sync entry points returns null without a GL error.
				if (upload.fence == null) __useFences = false;
			}
			if (upload.fence != null)
			{
				// Flush in the producing context; a wait in another context cannot flush it.
				__gl.flush();
			}
			else
			{
				// Compatibility path for contexts without GL 3.2 / ARB_sync.
				__gl.finish();
			}
			var syncError = __gl.getError();
			if (syncError != __gl.NO_ERROR) throw 'OpenGL texture synchronization failed: $syncError';
		}
		catch (exception:Dynamic)
		{
			error = exception;
		}

		var released = false;
		try
		{
			released = __shared.releaseCurrent();
		}
		catch (exception:Dynamic)
		{
			if (error == null) error = exception;
		}
		if (!released)
		{
			var detail = error == null ? "" : ': ${error}';
			throw new TextureUploadBackendError('Could not release the upload OpenGL context${detail}', true);
		}
		if (error != null) throw error;
	}

	public function isReady(handle:TextureUploadHandle):Bool
	{
		var upload:OpenGLTextureUploadHandle = cast handle;
		if (upload.fence == null) return true;
		// Temporary hitch experiment: leave one render callback before the first GL poll.
		if (upload.deferFirstPoll)
		{
			upload.deferFirstPoll = false;
			return false;
		}
		var gl = __context.__context.gl;
		var status = gl.clientWaitSync(upload.fence, 0, Int64.ofInt(0));
		if (status == gl.TIMEOUT_EXPIRED) return false;
		if (status != gl.ALREADY_SIGNALED && status != gl.CONDITION_SATISFIED)
			throw new TextureUploadBackendError('Could not poll the texture upload fence: $status (GL error ${gl.getError()})', true);
		gl.deleteSync(upload.fence);
		upload.fence = null;
		return true;
	}

	public function complete(bitmap:BitmapData, image:Image, handle:TextureUploadHandle):Void
	{
		var upload:OpenGLTextureUploadHandle = cast handle;
		if (upload.fence != null) throw "Texture upload is not ready for completion";
		if (__hasCurrentTexture(bitmap, image))
		{
			// The renderer may have uploaded the bitmap while this job was in flight.
			if (upload.texture != null) upload.texture.dispose();
			upload.texture = null;
			return;
		}
		if (upload.texture == null || bitmap.__texture != upload.previousTexture || bitmap.__textureContext != upload.previousContext)
		{
			throw "BitmapData's texture changed during asynchronous upload";
		}

		var texture = upload.texture;
		// Binding after the worker finishes makes shared changes visible here.
		__context.__bindGLTexture2D(texture.__textureID);
		texture.__setLevelMemory(0, image.width * image.height * 4);
		bitmap.__texture = texture;
		bitmap.__textureContext = __context.__context;
		bitmap.__textureWidth = image.width;
		bitmap.__textureHeight = image.height;
		bitmap.__textureVersion = image.version;
		upload.texture = null;
	}

	public function cancel(handle:TextureUploadHandle, contextAvailable:Bool):Void
	{
		if (handle != null)
		{
			var upload:OpenGLTextureUploadHandle = cast handle;
			if (contextAvailable)
			{
				if (upload.fence != null) __context.__context.gl.deleteSync(upload.fence);
				if (upload.texture != null) upload.texture.dispose();
			}
			upload.fence = null;
			upload.texture = null;
		}
	}

	public function dispose():Void
	{
		// Lime refuses to destroy a context still current on another thread.
		if (__shared != null && __shared.dispose()) __shared = null;
	}

	private function __hasCurrentTexture(bitmap:BitmapData, image:Image):Bool
	{
		return bitmap.__texture != null && bitmap.__textureContext == __context.__context && bitmap.__texture.__textureID != null
			&& bitmap.__textureVersion >= image.version;
	}

	private function __uploadPixels(image:Image, texture:RectangleTexture):Void
	{
		var maxSize = __gl.getInteger(__gl.MAX_TEXTURE_SIZE);
		if (image.width > maxSize || image.height > maxSize) throw "Bitmap exceeds the maximum texture size";
		if (image.width * 1.0 * image.height * 4 > 0x7FFFFFFF) throw "Bitmap pixel buffer is too large";
		if (image.format != RGBA32 && image.format != BGRA32 && image.format != ARGB32) throw "Unsupported bitmap pixel format";
		// Cropped, ARGB and straight-alpha images need a tightly packed,
		// premultiplied RGBA buffer. Conversion stays on the worker.
		if (image.offsetX != 0 || image.offsetY != 0 || image.width != image.buffer.width || image.height != image.buffer.height
			|| image.format == ARGB32 || (image.transparent && !image.premultiplied))
		{
			var pixels:Bytes = image.getPixels(image.rect, RGBA32);
			if (pixels == null || pixels.length != image.width * image.height * 4) throw "Could not read bitmap pixels";
			var buffer = new ImageBuffer(new UInt8Array(pixels), image.width, image.height);
			buffer.transparent = image.transparent;
			image = new Image(buffer);
			if (image.transparent) image.premultiplied = true;
		}

		var data = image.data;
		if (data == null || data.byteLength < image.width * image.height * 4) throw "Bitmap pixel buffer is too small";
		var format = image.format == BGRA32 ? 0x80E1 : __gl.RGBA;
		__gl.bindTexture(__gl.TEXTURE_2D, texture.__textureID);
		__gl.pixelStorei(__gl.UNPACK_ALIGNMENT, 1);
		__gl.texImage2D(__gl.TEXTURE_2D, 0, __gl.RGBA, image.width, image.height, 0, format, __gl.UNSIGNED_BYTE, data);
		var error = __gl.getError();
		if (error != __gl.NO_ERROR)
		{
			__gl.bindTexture(__gl.TEXTURE_2D, null);
			throw 'OpenGL texture upload failed: ${error}';
		}

		__gl.bindTexture(__gl.TEXTURE_2D, null);
		error = __gl.getError();
		if (error != __gl.NO_ERROR) throw 'OpenGL texture synchronization failed: ${error}';
	}
}

private class OpenGLTextureUploadHandle implements TextureUploadHandle
{
	public var fence:GLSync;
	public var deferFirstPoll:Bool = true;
	public var texture:RectangleTexture;
	public var previousTexture:TextureBase;
	public var previousContext:RenderContext;

	public function new(texture:RectangleTexture, previousTexture:TextureBase, previousContext:RenderContext)
	{
		this.texture = texture;
		this.previousTexture = previousTexture;
		this.previousContext = previousContext;
	}
}
#end
