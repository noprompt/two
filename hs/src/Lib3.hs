{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs #-}
{-# OPTIONS_GHC -Wno-unused-top-binds #-}
module Lib3
    ( evalString
    , emptyFrugalSearch
    , emptyGreedySearch
    , repl) where

import Control.Applicative (Alternative)
import qualified Text.Parsec as P
import System.Console.Isocline (readline)
import qualified Control.Monad.State as MState
import Control.Monad.Trans (lift)

import qualified Language.Two.Environment as Environment
import Language.Two.Environment
    ( Environment )
     
import Language.Two.Eval
    ( eval )
    
import Language.Two.Parser
    (parse)
    
import Language.Two.TypeClasses
    ( Mixed (..)
    , Searchable (..) )

import Language.Two.Logic
    ( Logic (..) )    


-- Implementation

-- instance TwoShow Bindings where
--     twoShow :: Bindings -> String
--     twoShow bs = "{" ++ showEntries bs ++ "}"
--         where
--             showEntries = List.intercalate ", " . map showEntry . Map.toList
--             showEntry (k, v) = twoShow k ++ " = " ++ twoShow v

-- GreedySearch

newtype GreedySearch a = GreedySearch [a]
    deriving
        ( Alternative
        , Applicative
        , Foldable
        , Functor
        , Monad
        , MonadFail
        , Monoid
        , Semigroup
        , Show )

instance Searchable GreedySearch where
    search :: (b -> GreedySearch a) -> [b] -> GreedySearch a
    search = foldMap

instance Logic GreedySearch where
    one :: GreedySearch a -> GreedySearch a -> GreedySearch a
    one (GreedySearch []) xs = xs
    one xs  _ = xs

    any :: GreedySearch a -> GreedySearch a -> GreedySearch a
    any = (<>)

emptyGreedySearch :: GreedySearch Environment
emptyGreedySearch = GreedySearch [ Environment.empty ]

-- FrugalSearch

newtype FrugalSearch a = FrugalSearch [a]
    deriving
        ( Applicative
        , Functor
        , Monad
        , MonadFail
        , Show )


instance Mixed FrugalSearch where
    mix :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    mix (FrugalSearch xs) (FrugalSearch ys) = FrugalSearch (mix xs ys)


instance Logic FrugalSearch where
    any :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    any = mix
    
    one :: FrugalSearch a -> FrugalSearch a -> FrugalSearch a
    one (FrugalSearch []) xs = xs
    one xs _ = xs


instance Searchable FrugalSearch where
    search :: (b -> FrugalSearch a) -> [b] -> FrugalSearch a
    search _ [] = FrugalSearch []
    search f (x:xs) = mix (f x) (search f xs)


emptyFrugalSearch :: FrugalSearch Environment
emptyFrugalSearch = FrugalSearch [ Environment.empty ]

-- Parse + Eval

evalString :: (Show a, Logic m) => String -> m a -> Either P.ParseError (m a)
evalString text m =
    case parse text of
        Right c ->
            Right (eval c m)
        Left parseError ->
            Left parseError


type ReplState a = MState.StateT a IO

repl :: (Show a, Logic m) => m a -> IO ()
repl = MState.evalStateT loop
    where
        loop = do
            input <- lift $ readline "Two"
            if input == ":quit"
                then return ()
                else do
                    state <- MState.get
                    case evalString input state of
                        Left err -> do
                            lift $ putStr "Error: "
                            lift $ print err
                            loop
                        Right newState -> do
                            lift $ mapM_ (\s -> do
                                putStr "Object: "
                                putStrLn . repr $ getObject s
                                putStr "Variables: "
                                putStrLn . repr $ getVars s
                                return ()
                                ) newState
                            MState.put newState
                            loop