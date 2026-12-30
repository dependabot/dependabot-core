scalaVersion := "2.13.12"

val zioVersion = "2.1.0"

libraryDependencies ++= Seq(
  "dev.zio" %% "zio"          % zioVersion,
  "dev.zio" %% "zio-test"     % zioVersion % Test,
  "dev.zio" %% "zio-test-sbt" % zioVersion % Test
)
libraryDependencies += "com.google.guava" % "guava" % "33.0.0-jre"
