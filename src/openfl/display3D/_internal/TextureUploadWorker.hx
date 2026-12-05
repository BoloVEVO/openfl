package openfl.display3D._internal;

#if !flash
import openfl.display.BitmapData;
import openfl.display3D.Context3D;
import openfl.utils.Future;
import openfl.utils.Promise;
#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
import haxe.ds.ObjectMap;
import lime.graphics.Image;
import lime.graphics.ImageBuffer;
import lime.graphics.RenderContext;
import lime.system.ThreadPool;
import lime.system.WorkOutput.ThreadMode;
import lime.system.WorkOutput;
import lime.ui.Window;
import lime.utils.UInt8Array;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadBackendError;
import openfl.display3D._internal.TextureUploadBackend.TextureUploadHandle;
#end

/**
	Coordinates asynchronous uploads through a renderer-specific backend.
**/
@:access(openfl.display.BitmapData)
@:access(openfl.display.Stage)
@:access(openfl.display3D.Context3D)
@:noCompletion class TextureUploadWorker
{
	#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
	private static var __workers:ObjectMap<Context3D, TextureUploadWorker> = new ObjectMap();

	private var __context:Context3D;
	private var __renderContext:RenderContext;
	private var __window:Window;
	private var __backend:TextureUploadBackend;
	private var __pool:ThreadPool;
	private var __jobs:Array<TextureUploadJob> = [];
	private var __active:TextureUploadJob;
	private var __result:TextureUploadResult;
	private var __closed:Bool = false;
	private var __stopReason:String;

	private function new(context:Context3D)
	{
		__context = context;
		__renderContext = context.__context;
		__window = context.__stage.window;

		__window.onRender.add(__onRender, false, 1000);
		__window.onRenderContextLost.add(__onContextLost);
		__window.onClose.add(__onWindowClose);
	}
	#end

	public static function upload(source:BitmapData, context:Context3D):Future<BitmapData>
	{
		#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
		if (context == null
			|| context.__stage == null
			|| context.__context == null
			|| context.__stage.window == null
			|| context.__stage.window.context != context.__context)
		{
			return cast Future.withError("An active Context3D is required");
		}
		if (source == null
			|| !source.readable
			|| source.image == null
			|| source.image.buffer == null
			|| source.image.buffer.data == null
			|| source.image.buffer.bitsPerPixel != 32
			|| source.width <= 0
			|| source.height <= 0
			|| source.image.width != source.width
			|| source.image.height != source.height)
		{
			return cast Future.withError("A readable 32-bit bitmap with pixel data is required");
		}

		var worker = __workers.get(context);
		if (worker == null)
		{
			worker = new TextureUploadWorker(context);
			__workers.set(context, worker);
		}

		var promise = new Promise<BitmapData>();
		worker.__jobs.push(new TextureUploadJob(source, promise));
		return promise.future;
		#else
		return cast Future.withError("Asynchronous texture upload requires Haxe 4.3 and native threads");
		#end
	}

	#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
	private function __onRender(renderContext:RenderContext):Void
	{
		if (__closed) return;
		if (__context.__context != __renderContext || renderContext != __renderContext)
		{
			__stop("The rendering context changed during texture upload");
			return;
		}

		if (__pool == null)
		{
			try
			{
				__backend = TextureUploadBackendFactory.create(__context, __window);
				__pool = new ThreadPool(1, 1, MULTI_THREADED);
				__pool.onComplete.add(__onUploadComplete);
				__pool.onUncaughtError.add(__onUploadError);
			}
			catch (exception:Dynamic)
			{
				__stop('Could not start the texture upload backend: ${exception}');
				return;
			}
		}

		if (__result != null)
		{
			// The worker has submitted the pixels, but the GPU may still be busy.
			if (__result.error == null)
			{
				try
				{
					if (!__isSourceCurrent(__result.job)) throw "BitmapData was modified or disposed during texture upload";
					if (!__backend.isReady(__result.job.handle)) return;
				}
				catch (exception:Dynamic)
				{
					__result.error = exception;
					__result.fatal = __isFatal(exception);
				}
			}
			var result = __result;
			__result = null;
			__active = null;
			var job = result.job;
			if (result.error != null)
			{
				__backend.cancel(job.handle, true);
				if (result.fatal) __stop("The texture upload backend cannot process further uploads");
				var promise = job.promise;
				job.release();
				promise.error(result.error);
				if (__closed) return;
			}
			else
			{
				var error:Dynamic = null;
				try
				{
					if (!__isSourceCurrent(job)) throw "BitmapData was modified or disposed during texture upload";
					__backend.complete(job.source, job.image, job.handle);
				}
				catch (exception:Dynamic)
				{
					error = exception;
				}

				if (error == null)
				{
					var source = job.source;
					var promise = job.promise;
					job.release();
					promise.complete(source);
				}
				else
				{
					__backend.cancel(job.handle, true);
					if (__isFatal(error)) __stop("The texture upload backend cannot process further uploads");
					var promise = job.promise;
					job.release();
					promise.error(error);
				}
			}
		}

		if (__closed || __active != null || __jobs.length == 0) return;
		// Prepare at most one texture at a time while the renderer is busy.
		var job = __jobs.shift();
		try
		{
			if (!__isSourceCurrent(job)) throw "BitmapData was modified or disposed during texture upload";
			job.handle = __backend.prepare(job.source, job.image);
			if (job.handle == null) throw "The texture upload backend did not prepare an upload";
			__active = job;
			__pool.run(__doUpload, job, MULTI_THREADED);
		}
		catch (exception:Dynamic)
		{
			__active = null;
			if (job.handle != null) __backend.cancel(job.handle, true);
			if (__isFatal(exception)) __stop("The texture upload backend cannot process further uploads");
			var promise = job.promise;
			job.release();
			promise.error(exception);
		}
	}

	private function __doUpload(state:Dynamic, output:WorkOutput):Void
	{
		var job:TextureUploadJob = cast state;
		var error:Dynamic = null;
		var fatal = false;
		try
		{
			if (ThreadPool.isMainThread()) throw "Texture upload requires a background thread";
			__backend.upload(job.image, job.handle);
		}
		catch (exception:Dynamic)
		{
			error = exception;
			fatal = __isFatal(exception);
		}
		output.sendComplete({job: job, error: error, fatal: fatal});
	}

	private static function __isFatal(error:Dynamic):Bool
	{
		return Std.isOfType(error, TextureUploadBackendError) && (cast error : TextureUploadBackendError).fatal;
	}

	private static function __isSourceCurrent(job:TextureUploadJob):Bool
	{
		var bitmap = job.source;
		var image = job.image;
		return bitmap.__isValid
			&& bitmap.readable
			&& bitmap.image == image
			&& image.buffer == job.buffer
			&& image.buffer.data == job.pixels
			&& image.buffer.width == job.bufferWidth
			&& image.buffer.height == job.bufferHeight
			&& image.buffer.bitsPerPixel == 32
			&& image.version == job.version
			&& bitmap.width == job.width
			&& bitmap.height == job.height
			&& image.width == job.width
			&& image.height == job.height
			&& image.offsetX == job.offsetX
			&& image.offsetY == job.offsetY
			&& image.format == job.format
			&& image.premultiplied == job.premultiplied
			&& image.transparent == job.transparent;
	}

	private function __onUploadComplete(value:Dynamic):Void
	{
		__result = cast value;
		if (__closed) __finishShutdown();
	}

	private function __onUploadError(error:haxe.Exception):Void
	{
		__result = {job: __active, error: error, fatal: true};
		if (__closed) __finishShutdown();
	}

	private function __onContextLost():Void
	{
		__stop("The rendering context was lost during texture upload");
	}

	private function __onWindowClose():Void
	{
		__stop("The window closed during texture upload");
	}

	private function __stop(reason:String):Void
	{
		if (__closed) return;
		__closed = true;
		__stopReason = reason;
		__workers.remove(__context);
		__window.onRender.remove(__onRender);
		__window.onRenderContextLost.remove(__onContextLost);
		__window.onClose.remove(__onWindowClose);
		// An active job must finish before its backend can be disposed.
		if (__active == null || __result != null) __finishShutdown();
	}

	private function __finishShutdown():Void
	{
		if (__pool != null)
		{
			__pool.onComplete.remove(__onUploadComplete);
			__pool.onUncaughtError.remove(__onUploadError);
			__pool.minThreads = 0;
			__pool.cancel();
			__pool = null;
		}
		if (__backend != null)
		{
			if (__active != null && __active.handle != null) __backend.cancel(__active.handle, false);
			__backend.dispose();
		}
		__backend = null;
		var active = __active;
		__active = null;
		__result = null;
		var jobs = __jobs;
		__jobs = [];
		if (active != null)
		{
			var promise = active.promise;
			active.release();
			promise.error(__stopReason);
		}
		for (job in jobs)
		{
			var promise = job.promise;
			job.release();
			promise.error(__stopReason);
		}
	}
	#end
}

#if (cpp && lime_threads && !cppia && haxe_ver >= 4.3)
private class TextureUploadJob
{
	public var source:BitmapData;
	public var image:Image;
	public var buffer:ImageBuffer;
	public var pixels:UInt8Array;
	public var bufferWidth:Int;
	public var bufferHeight:Int;
	public var version:Int;
	public var width:Int;
	public var height:Int;
	public var offsetX:Int;
	public var offsetY:Int;
	public var format:lime.graphics.PixelFormat;
	public var premultiplied:Bool;
	public var transparent:Bool;
	public var promise:Promise<BitmapData>;
	public var handle:TextureUploadHandle;

	public function release():Void
	{
		source = null;
		image = null;
		buffer = null;
		pixels = null;
		promise = null;
		handle = null;
	}

	public function new(source:BitmapData, promise:Promise<BitmapData>)
	{
		this.source = source;
		this.image = source.image;
		this.buffer = image.buffer;
		this.pixels = image.buffer.data;
		this.bufferWidth = image.buffer.width;
		this.bufferHeight = image.buffer.height;
		this.version = image.version;
		this.width = source.width;
		this.height = source.height;
		this.offsetX = image.offsetX;
		this.offsetY = image.offsetY;
		this.format = image.format;
		this.premultiplied = image.premultiplied;
		this.transparent = image.transparent;
		this.promise = promise;
	}
}

private typedef TextureUploadResult =
{
	var job:TextureUploadJob;
	var error:Dynamic;
	var fatal:Bool;
}
#end
#end
